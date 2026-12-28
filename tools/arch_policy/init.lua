-- 单真源 Clean Architecture 策略引擎：编译 levels.edn + policy.json，执行门禁、投影 policy.edn 与防漂移校验。
local json = require("dkjson")
local edn = require("tools.arch_policy.edn")
local cycles = require("tools.arch_policy.cycles")
local scan = require("tools.arch_policy.scan")

local M = {}

local DEFAULT_POLICY_PATH = "tools/arch_policy/policy.json"
local DEFAULT_LEVELS_PATH = "tools/arch_policy/levels.edn"
local FREE_POLICY_KEYS = { [":proposals"] = true, [":omit"] = true }
local DRIFT_HINT = "请先修改 tools/arch_policy/levels.edn 或 tools/arch_policy/policy.json，再同步投影根目录 policy.edn。"

local function read_text(path)
  local f, err = io.open(path, "rb")
  if not f then error("无法读取文件 " .. path .. ": " .. tostring(err), 0) end
  local text = f:read("*a")
  f:close()
  return text
end

local function matches_any(value, patterns)
  for i = 1, #patterns do
    if value:match(patterns[i]) ~= nil then return true end
  end
  return false
end

-- 编译 policy.json 与 levels.edn，强制防双真源、组件双射、substrate 位置不变量与层号推导。
function M.compile(raw_policy, level_groups, level_lines, levels_source)
  if type(raw_policy) ~= "table" then error("策略对象必须为 table", 0) end
  if type(raw_policy.component_rules) ~= "table" or #raw_policy.component_rules == 0 then
    error("policy.json 缺少非空 component_rules", 0)
  end
  if type(level_groups) ~= "table" or #level_groups == 0 then
    error("levels.edn 缺少非空 :levels", 0)
  end

  local by_component = {}
  for _, rule in ipairs(raw_policy.component_rules) do
    if rule.layer ~= nil then
      error(string.format(
        "禁止在 policy.json 中声明数字 layer（组件 %s）；层序唯一真源为 %s",
        tostring(rule.component or rule.name), tostring(levels_source or DEFAULT_LEVELS_PATH)
      ), 0)
    end
    local comp = rule.component or rule.name
    if type(comp) ~= "string" or comp == "" then error("component_rules 含空组件名", 0) end
    if by_component[comp] ~= nil then error("component_rules 含重复组件: " .. comp, 0) end
    by_component[comp] = rule
  end

  local seen_in_levels = {}
  local group_count = #level_groups
  for group_idx, group in ipairs(level_groups) do
    local has_substrate, has_ordinary = false, false
    for _, comp in ipairs(group) do
      local rule = by_component[comp]
      if rule == nil then
        local ln = level_lines and level_lines[comp] or 0
        error(string.format("%s (line %d): unknown component '%s'", tostring(levels_source or "levels.edn"), ln, comp), 0)
      end
      seen_in_levels[comp] = true
      if rule.substrate == true then
        if group_idx ~= 1 then
          error("substrate 组件必须独占最内层第 1 组: " .. comp, 0)
        end
        has_substrate = true
      else
        has_ordinary = true
      end
    end
    if has_substrate and has_ordinary then
      error("substrate 组件禁止与普通组件混在同一层组", 0)
    end
  end

  for comp in pairs(by_component) do
    if not seen_in_levels[comp] then
      error("levels.edn 缺少 policy.json 已声明组件: " .. comp, 0)
    end
  end

  -- 推导内层优先 rank（0..group_count-1，与 uml-viewer 完全一致）与外层优先 layer（group_count..1）。
  local rank_by_comp = {}
  for group_idx, group in ipairs(level_groups) do
    local rank = group_idx - 1
    local layer = group_count - group_idx + 1
    for _, comp in ipairs(group) do
      local rule = by_component[comp]
      rule.rank = rank
      rank_by_comp[comp] = rank
      if rule.substrate ~= true then
        rule.layer = layer
      else
        rule.layer = nil
      end
    end
  end

  raw_policy.level_groups = level_groups
  raw_policy._compiled = true
  raw_policy._by_component = by_component
  raw_policy.rank_of = function(module_id)
    local cur = module_id
    while cur and cur ~= "" do
      if rank_by_comp[cur] ~= nil then return rank_by_comp[cur] end
      cur = cur:match("^(.+)%.[^.]+$")
    end
    local rule = M.component_rule(raw_policy, module_id)
    return rule and rule.rank or nil
  end
  return raw_policy
end

function M.load(policy_path, levels_path)
  local p_path = policy_path or DEFAULT_POLICY_PATH
  local l_path = levels_path or DEFAULT_LEVELS_PATH
  local raw, _, err = json.decode(read_text(p_path))
  if not raw then error("解析 " .. p_path .. " 失败: " .. tostring(err), 0) end
  local groups, lines = edn.read_levels(read_text(l_path), l_path)
  return M.compile(raw, groups, lines, l_path)
end

function M.component_rule(policy, module_id)
  for _, rule in ipairs(policy.component_rules or {}) do
    if matches_any(module_id, rule.match or {}) then return rule end
  end
  return nil
end

function M.declared_layer(policy, module_id)
  local rule = M.component_rule(policy, module_id)
  if not rule then return nil, nil end
  if rule.substrate == true then return "substrate", rule end
  return rule.layer, rule
end

local function is_layer_upward(from_layer, to_layer)
  if from_layer == "substrate" then return to_layer ~= "substrate" end
  if to_layer == "substrate" then return false end
  return from_layer > to_layer
end

local function same_member_set(a, b)
  if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then return false end
  local set = {}
  for _, v in ipairs(a) do set[v] = true end
  for _, v in ipairs(b) do if not set[v] then return false end end
  return true
end

local function find_cycle_waiver(policy, view, members)
  for _, waiver in ipairs(policy.allowed_cycles or {}) do
    if waiver.view == view and same_member_set(waiver.nodes, members) then
      return waiver
    end
  end
  return nil
end

-- 遍历根视图 "" 与所有真前缀视图，检查命名空间投影环（Tarjan SCC + MFAS/Eades + BFS）。
local function check_projection_cycles(policy, sorted_modules, internal_edges)
  local view_set = { [""] = true }
  for _, mod_id in ipairs(sorted_modules) do
    local prefix = mod_id:match("^(.+)%.[^.]+$")
    while prefix and prefix ~= "" do
      view_set[prefix] = true
      prefix = prefix:match("^(.+)%.[^.]+$")
    end
  end

  local views = {}
  for v in pairs(view_set) do views[#views + 1] = v end
  table.sort(views)

  local violations = {}
  for _, view in ipairs(views) do
    local child_of, node_set = {}, {}
    local prefix_dot = view == "" and "" or (view .. ".")
    for _, mod_id in ipairs(sorted_modules) do
      if view == "" then
        local child = mod_id:match("^([^.]+)")
        if child then
          child_of[mod_id] = child
          node_set[child] = true
        end
      elseif mod_id:sub(1, #prefix_dot) == prefix_dot then
        local rest = mod_id:sub(#prefix_dot + 1)
        local seg = rest:match("^([^.]+)")
        if seg then
          local child = prefix_dot .. seg
          child_of[mod_id] = child
          node_set[child] = true
        end
      end
    end

    local adj, link_seen = {}, {}
    local nodes = {}
    for n in pairs(node_set) do
      nodes[#nodes + 1] = n
      adj[n] = {}
    end
    table.sort(nodes)

    for _, e in ipairs(internal_edges) do
      local cf, ct = child_of[e.from], child_of[e.to]
      if cf and ct and cf ~= ct then
        local sig = cf .. "->" .. ct
        if not link_seen[sig] then
          link_seen[sig] = true
          adj[cf][#adj[cf] + 1] = ct
        end
      end
    end
    for _, n in ipairs(nodes) do table.sort(adj[n]) end

    for _, comp in ipairs(cycles.tarjan_sccs(nodes, adj)) do
      for _, path in ipairs(cycles.paths(comp, adj)) do
        local members, member_seen = {}, {}
        for i = 1, #path - 1 do
          if not member_seen[path[i]] then
            member_seen[path[i]] = true
            members[#members + 1] = path[i]
          end
        end
        if not find_cycle_waiver(policy, view, members) then
          violations[#violations + 1] = {
            kind = "projection_cycle",
            view = view == "" and "<root>" or view,
            cycle = path,
            message = string.format(
              "projection_cycle [%s]: %s",
              view == "" and "<root>" or view,
              table.concat(path, " -> ")
            ),
          }
        end
      end
    end
  end
  return violations
end

-- 执行单真源 Clean Architecture 全项门禁：未编译拦截、孤儿模块、层逆向、显式禁向与命名空间投影环。
function M.check(policy, graph)
  local violations = {}
  if type(policy) ~= "table" or not policy._compiled then
    return { { kind = "invalid_policy", message = "invalid_policy: 策略尚未经 levels.edn 编译" } }
  end
  for _, rule in ipairs(policy.component_rules or {}) do
    if rule.substrate ~= true and (type(rule.layer) ~= "number" or rule.layer < 1) then
      return { { kind = "invalid_policy", message = "invalid_policy: 缺少合法编译层号 " .. tostring(rule.component) } }
    end
  end

  local sorted_modules = {}
  for mod_id in pairs(graph.modules or {}) do sorted_modules[#sorted_modules + 1] = mod_id end
  table.sort(sorted_modules)

  local layer_of = {}
  for _, mod_id in ipairs(sorted_modules) do
    local layer = M.declared_layer(policy, mod_id)
    if layer == nil then
      violations[#violations + 1] = {
        kind = "unclassified_module",
        module_id = mod_id,
        message = "unclassified_module: " .. mod_id,
      }
    else
      layer_of[mod_id] = layer
    end
  end

  local internal_edges = {}
  for _, e in ipairs(graph.edges or {}) do
    if not e.foreign then
      internal_edges[#internal_edges + 1] = e
      local fl, tl = layer_of[e.from], layer_of[e.to]
      if fl ~= nil and tl ~= nil and is_layer_upward(fl, tl) then
        violations[#violations + 1] = {
          kind = "layer_violation",
          from = e.from,
          to = e.to,
          from_layer = fl,
          to_layer = tl,
          message = string.format(
            "layer_violation: %s (layer=%s) -> %s (layer=%s)",
            e.from, tostring(fl), e.to, tostring(tl)
          ),
        }
      end
    end

    for _, frule in ipairs(policy.forbidden_dependency_rules or {}) do
      if matches_any(e.from, frule.from or {}) and matches_any(e.to, frule.to or {}) then
        violations[#violations + 1] = {
          kind = "forbidden_dependency",
          rule = frule.name,
          description = frule.description,
          from = e.from,
          to = e.to,
          message = string.format(
            "forbidden_dependency [%s]: %s -> %s (%s)",
            tostring(frule.name), e.from, e.to, tostring(frule.description or "")
          ),
        }
      end
    end
  end

  for _, ext in ipairs(graph.unmatched_externals or {}) do
    violations[#violations + 1] = {
      kind = "unmatched_external",
      from = ext.from,
      to = ext.to,
      message = string.format("unmatched_external: %s -> %s", ext.from, ext.to),
    }
  end

  for _, warn in ipairs(graph.syntax_warnings or {}) do
    violations[#violations + 1] = {
      kind = "syntax_parity_warning",
      message = "syntax_parity_warning: " .. warn,
    }
  end

  for _, cyc in ipairs(check_projection_cycles(policy, sorted_modules, internal_edges)) do
    violations[#violations + 1] = cyc
  end

  table.sort(violations, function(a, b) return a.message < b.message end)
  return violations
end

-- 将编译后的策略投影为多根 policy.edn 文本。
function M.project_uml_policy(policy)
  if not policy._compiled then error("无法投影未编译的策略", 0) end
  local lines = {}
  lines[#lines + 1] = string.format('{:title "%s"', policy.title)

  local src_lines = {}
  for i, s in ipairs(policy.sources or {}) do
    local entry = string.format('{:lang :%s :prefix "%s" :root "%s"}', s.lang or "lua", s.prefix or s.root, s.root)
    if i == 1 then
      src_lines[#src_lines + 1] = " :sources [" .. entry
    else
      src_lines[#src_lines + 1] = "           " .. entry
    end
  end
  if #src_lines > 0 then
    src_lines[#src_lines] = src_lines[#src_lines] .. "]"
    for _, ln in ipairs(src_lines) do lines[#lines + 1] = ln end
  else
    lines[#lines + 1] = " :sources []"
  end

  local ex_items = {}
  for _, e in ipairs(policy.exclude or {}) do ex_items[#ex_items + 1] = string.format('"%s"', e) end
  lines[#lines + 1] = " :exclude [" .. table.concat(ex_items, " ") .. "]"

  local fg_items = {}
  for _, f in ipairs(policy.foreign or {}) do fg_items[#fg_items + 1] = ":" .. f end
  lines[#lines + 1] = " :foreign [" .. table.concat(fg_items, " ") .. "]"

  lines[#lines + 1] = " :hierarchical true"

  for i, grp in ipairs(policy.level_groups or {}) do
    local kw = {}
    for _, comp in ipairs(grp) do kw[#kw + 1] = ":" .. comp end
    local vec = "[" .. table.concat(kw, " ") .. "]"
    if i == 1 then
      lines[#lines + 1] = " :levels [" .. vec
    else
      lines[#lines + 1] = "          " .. vec
    end
  end
  lines[#lines] = lines[#lines] .. "]"
  lines[#lines + 1] = string.format(' :out "%s"}', policy.out or "docs/uml/se-snake100.edn")
  return table.concat(lines, "\n") .. "\n"
end

-- 四分区语义防漂移守卫：受控投影键严格一致（含嵌套 map 键序无关）、:out 受限、:proposals/:omit 自由、闭世界拒未知键。
function M.check_uml_policy_drift(policy_text, projected_text, allowed_out_prefix)
  local ok_p, actual = pcall(edn.canonicalize_top_level, policy_text, "policy.edn")
  if not ok_p then return { "policy.edn 语法错误: " .. tostring(actual), DRIFT_HINT } end
  local ok_e, expected = pcall(edn.canonicalize_top_level, projected_text, "<projected>")
  if not ok_e then return { "投影模板语法错误: " .. tostring(expected) } end

  local violations = {}
  local out_prefix = allowed_out_prefix or "docs/uml/"

  -- 1. 受控投影键（除 :out 外）逐键严格一致。
  local expected_keys = {}
  for k in pairs(expected) do expected_keys[#expected_keys + 1] = k end
  table.sort(expected_keys)
  for _, key in ipairs(expected_keys) do
    if key ~= ":out" then
      if actual[key] == nil then
        violations[#violations + 1] = "policy.edn 缺少受控投影键 " .. key
      elseif actual[key] ~= expected[key] then
        violations[#violations + 1] = string.format(
          "policy.edn 键 %s 漂移: expected=%s got=%s", key, expected[key], actual[key]
        )
      end
    end
  end

  -- 2. :out 必须存在且为允许前缀下的双引号字符串。
  local out_val = actual[":out"]
  if out_val == nil then
    violations[#violations + 1] = "policy.edn 缺少 :out"
  else
    local inner = out_val:match('^"(.*)"$')
    if not inner or inner:sub(1, #out_prefix) ~= out_prefix then
      violations[#violations + 1] = string.format(
        "policy.edn :out 必须位于 %s 下（当前为 %s）", out_prefix, out_val
      )
    end
  end

  -- 3. 闭世界检查：除受控投影键与自由键（:proposals/:omit）外一律拒绝。
  local actual_keys = {}
  for k in pairs(actual) do actual_keys[#actual_keys + 1] = k end
  table.sort(actual_keys)
  for _, key in ipairs(actual_keys) do
    if expected[key] == nil and not FREE_POLICY_KEYS[key] then
      violations[#violations + 1] = "policy.edn 含未声明顶层键 " .. key
    end
  end

  if #violations > 0 then
    violations[#violations + 1] = DRIFT_HINT
  end
  return violations
end

M.edn = edn
M.cycles = cycles
M.scan = scan
M.scan_graph = scan.scan_graph
M.reconcile_ir = scan.reconcile_ir
M.locate_uml_viewer = scan.locate_uml_viewer
M.run_uml_viewer_ir = scan.run_uml_viewer_ir
M.extract_requires = scan.extract_requires

return M
