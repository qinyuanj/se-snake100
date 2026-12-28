-- 多源 Lua 依赖扫描器与 uml-viewer IR 自动对账模块：复用 tools/lua_scan.lua，消除第二套词法扫描器。
local lfs = require("lfs")
local lua_scan = require("tools.lua_scan")
local edn = require("tools.arch_policy.edn")

local M = {}

local function is_ident_char(ch)
  return ch ~= "" and ch:match("[%w_]") ~= nil
end

-- 从源码中提取全部静态 require 与 pcall(require, "...") 目标，同时返回潜在口径漂移告警。
function M.extract_requires(src)
  local scanned = lua_scan.scan(src)
  local code = scanned.code
  local no_comments = scanned.noComments
  local requires, warnings = {}, {}
  local pos = 1

  while true do
    local first, last = code:find("require", pos, true)
    if first == nil then break end

    local before = first > 1 and code:sub(first - 1, first - 1) or ""
    local after = code:sub(last + 1, last + 1)
    local is_global_require = false
    if before == "." then
      local prefix = code:sub(1, first - 1)
      local owner_start, owner = prefix:match("()([%a_][%w_]*)%s*%.$")
      is_global_require = owner == "_G"
        and (owner_start == 1 or prefix:sub(owner_start - 1, owner_start - 1):match("[%w_%.]") == nil)
    end

    if not is_ident_char(before) and not is_ident_char(after) then
      if before == "." and not is_global_require then
        local lit_pos = lua_scan.skip_space(no_comments, last + 1)
        if code:sub(lit_pos, lit_pos) == "(" then
          lit_pos = lua_scan.skip_space(no_comments, lit_pos + 1)
          local mod = lua_scan.read_string_literal(src, lit_pos)
          if mod ~= nil then
            warnings[#warnings + 1] = "member_require_literal: obj.require(" .. mod .. ")"
          end
        end
      elseif before ~= ":" then
        -- 识别 pcall(require, "mod") 形式以对齐 uml-viewer Rust LuaScanner。
        local before_pcall = code:sub(1, first - 1)
        local pcall_start = before_pcall:match("()pcall%s*%(%s*$")
        local handled_pcall = false
        if pcall_start ~= nil then
          local prev_ch = pcall_start > 1 and code:sub(pcall_start - 1, pcall_start - 1) or ""
          if prev_ch:match("[%w_%.:]") == nil then
            local comma_pos = lua_scan.skip_space(no_comments, last + 1)
            if code:sub(comma_pos, comma_pos) == "," then
              local arg_pos = lua_scan.skip_space(no_comments, comma_pos + 1)
              local raw_first = src:sub(arg_pos, arg_pos)
              local mod, next_pos = lua_scan.read_string_literal(src, arg_pos)
              if mod ~= nil then
                local tail = lua_scan.skip_space(no_comments, next_pos)
                local delim = no_comments:sub(tail, tail)
                if delim == ")" or delim == "," then
                  if raw_first == "[" then
                    warnings[#warnings + 1] = "long_string_require: " .. mod
                  end
                  requires[#requires + 1] = mod
                  handled_pcall = true
                end
              end
            end
          end
        end

        if not handled_pcall then
          local lit_pos = lua_scan.skip_space(no_comments, last + 1)
          local parenthesized = code:sub(lit_pos, lit_pos) == "("
          if parenthesized then
            lit_pos = lua_scan.skip_space(no_comments, lit_pos + 1)
          end
          local raw_first = src:sub(lit_pos, lit_pos)
          local mod, next_pos = lua_scan.read_string_literal(src, lit_pos)
          if mod ~= nil then
            local trailing = lua_scan.skip_space(no_comments, next_pos)
            local static_call = true
            if parenthesized then
              local delimiter = no_comments:sub(trailing, trailing)
              static_call = delimiter == ")" or delimiter == ","
            end
            if static_call then
              if raw_first == "[" then
                warnings[#warnings + 1] = "long_string_require: " .. mod
              end
              requires[#requires + 1] = mod
            end
          end
        end
      end
    end
    pos = last + 1
  end

  return requires, warnings
end

local function read_file(path)
  local f, err = io.open(path, "rb")
  if not f then error("无法读取文件 " .. path .. ": " .. tostring(err), 0) end
  local content = f:read("*a")
  f:close()
  return content
end

local function has_excluded_segment(rel_path, exclude_set)
  for seg in rel_path:gmatch("[^/]+") do
    if exclude_set[seg] or seg:sub(1, 1) == "." then return true end
  end
  return false
end

local function fold_foreign(target, foreign_list)
  local best = nil
  for _, prefix in ipairs(foreign_list or {}) do
    if target == prefix or target:sub(1, #prefix + 1) == prefix .. "." then
      if best == nil or #prefix > #best then best = prefix end
    end
  end
  return best
end

-- 按 policy.sources 与 policy.exclude 扫描多根 Lua 源码，产出模块表、边集与外链折叠结果。
function M.scan_graph(root_dir, policy)
  local root = (root_dir or "."):gsub("\\", "/"):gsub("/$", "")
  local exclude_set = {}
  for _, seg in ipairs(policy.exclude or {}) do exclude_set[seg] = true end

  local modules, file_of = {}, {}
  local raw_sources = {}

  for _, src_cfg in ipairs(policy.sources or {}) do
    local src_root = src_cfg.root
    local prefix = src_cfg.prefix or src_root
    local base = root .. "/" .. src_root

    local function visit(dir_abs, rel_dir)
      local attr = lfs.attributes(dir_abs)
      if not attr or attr.mode ~= "directory" then return end
      local entries = {}
      for entry in lfs.dir(dir_abs) do
        if entry ~= "." and entry ~= ".." then entries[#entries + 1] = entry end
      end
      table.sort(entries)
      for _, entry in ipairs(entries) do
        local child_abs = dir_abs .. "/" .. entry
        local child_rel = rel_dir == "" and entry or (rel_dir .. "/" .. entry)
        local cattr = lfs.attributes(child_abs)
        if cattr and cattr.mode == "directory" then
          if not has_excluded_segment(child_rel, exclude_set) then
            visit(child_abs, child_rel)
          end
        elseif cattr and cattr.mode == "file" and entry:match("%.lua$") and not entry:match("_spec%.lua$") then
          local stripped = child_rel:gsub("%.lua$", ""):gsub("/init$", "")
          local mod_id = stripped == "init" and prefix or (prefix .. "." .. stripped:gsub("/", "."))
          modules[mod_id] = true
          file_of[mod_id] = src_root .. "/" .. child_rel
          raw_sources[#raw_sources + 1] = { id = mod_id, path = src_root .. "/" .. child_rel, abs = child_abs }
        end
      end
    end

    visit(base, "")
  end

  local edges, edge_seen, foreign_nodes, unmatched_externals, syntax_warnings = {}, {}, {}, {}, {}
  table.sort(raw_sources, function(a, b) return a.id < b.id end)

  for _, item in ipairs(raw_sources) do
    local content = read_file(item.abs)
    local reqs, warns = M.extract_requires(content)
    for _, w in ipairs(warns) do
      syntax_warnings[#syntax_warnings + 1] = item.path .. ": " .. w
    end
    for _, raw_dst in ipairs(reqs) do
      local norm = raw_dst:gsub("/", ".")
      if norm:match("%.init$") then
        syntax_warnings[#syntax_warnings + 1] = item.path .. ": require 含 .init 后缀: " .. raw_dst
        norm = norm:gsub("%.init$", "")
      end
      local target, is_foreign = nil, false
      if modules[norm] then
        target = norm
      else
        local folded = fold_foreign(norm, policy.foreign)
        if folded then
          target = folded
          is_foreign = true
          foreign_nodes[folded] = true
        else
          unmatched_externals[#unmatched_externals + 1] = { from = item.id, to = norm, path = item.path }
        end
      end
      if target ~= nil and target ~= item.id then
        local sig = item.id .. "->" .. target
        if not edge_seen[sig] then
          edge_seen[sig] = true
          edges[#edges + 1] = { from = item.id, to = target, foreign = is_foreign }
        end
      end
    end
  end

  table.sort(edges, function(a, b)
    if a.from ~= b.from then return a.from < b.from end
    return a.to < b.to
  end)
  table.sort(syntax_warnings)

  return {
    modules = modules,
    file_of = file_of,
    edges = edges,
    foreign_nodes = foreign_nodes,
    unmatched_externals = unmatched_externals,
    syntax_warnings = syntax_warnings,
  }
end

local function kw_name(v)
  if type(v) == "string" and v:sub(1, 1) == ":" then return v:sub(2) end
  return v
end

-- 解析 uml-viewer ir 生成的 EDN 文本，与本地扫描图及编译后策略逐项全量对账。
function M.reconcile_ir(policy, graph, ir_text, ir_source)
  local doc = edn.parse_value(ir_text, ir_source or "uml-ir.edn")
  if type(doc) ~= "table" then
    return { "IR 根节点不是 map" }
  end

  local diffs = {}
  local ir_internal, ir_foreign, ir_levels = {}, {}, {}
  for _, cls in ipairs(doc[":classes"] or {}) do
    local id = kw_name(cls[":id"])
    if cls[":foreign"] == true then
      ir_foreign[id] = true
    else
      ir_internal[id] = true
      ir_levels[id] = cls[":level"]
    end
  end

  -- 1. 核对内部节点集与每节点 :level rank。
  for mod in pairs(graph.modules) do
    if not ir_internal[mod] then
      diffs[#diffs + 1] = "node_missing_in_ir: " .. mod
    else
      local expected_rank = policy.rank_of(mod)
      if ir_levels[mod] == nil then
        diffs[#diffs + 1] = "ir_unclassified_node: " .. mod
      elseif expected_rank ~= nil and ir_levels[mod] ~= expected_rank then
        diffs[#diffs + 1] = string.format(
          "ir_level_mismatch: %s expected=%s got=%s",
          mod, tostring(expected_rank), tostring(ir_levels[mod])
        )
      end
    end
  end
  for mod in pairs(ir_internal) do
    if not graph.modules[mod] then
      diffs[#diffs + 1] = "extra_node_in_ir: " .. mod
    end
  end

  -- 2. 核对 :foreign 节点集。
  for fnode in pairs(graph.foreign_nodes or {}) do
    if not ir_foreign[fnode] then
      diffs[#diffs + 1] = "foreign_missing_in_ir: " .. fnode
    end
  end
  for fnode in pairs(ir_foreign) do
    if not (graph.foreign_nodes and graph.foreign_nodes[fnode]) then
      diffs[#diffs + 1] = "extra_foreign_in_ir: " .. fnode
    end
  end

  -- 3. 核对全部边集、零 :violating true 与零 :inheritance。
  local local_edges, ir_edges = {}, {}
  for _, e in ipairs(graph.edges or {}) do
    local_edges[e.from .. "->" .. e.to] = true
  end

  local raw_edges = doc[":edges"] or doc[":deps"] or {}
  for _, e in ipairs(raw_edges) do
    local from_id, to_id = kw_name(e[":from"]), kw_name(e[":to"])
    local kind = kw_name(e[":kind"])
    local sig = tostring(from_id) .. "->" .. tostring(to_id)
    ir_edges[sig] = true
    if e[":violating"] == true then
      diffs[#diffs + 1] = "ir_violating_edge: " .. sig
    end
    if kind == "inheritance" then
      diffs[#diffs + 1] = "ir_inheritance_edge: " .. sig
    end
  end

  for sig in pairs(local_edges) do
    if not ir_edges[sig] then
      diffs[#diffs + 1] = "edge_missing_in_ir: " .. sig
    end
  end
  for sig in pairs(ir_edges) do
    if not local_edges[sig] then
      diffs[#diffs + 1] = "extra_edge_in_ir: " .. sig
    end
  end

  table.sort(diffs)
  return diffs
end

local function file_exists(path)
  if not path or path == "" then return false end
  local attr = lfs.attributes(path)
  return attr ~= nil and attr.mode == "file"
end

-- 定位本机可用的 uml-viewer 可执行文件：依次检查环境变量、兄弟仓构建产物与 PATH。
function M.locate_uml_viewer()
  local is_win = package.config:sub(1, 1) == "\\"
  local function norm_native(p)
    return is_win and p:gsub("/", "\\") or p
  end

  local env_bin = os.getenv("UML_VIEWER_BIN")
  if file_exists(env_bin) then return norm_native(env_bin) end

  local cwd = (lfs.currentdir() or "."):gsub("\\", "/"):gsub("/$", "")
  local parent = cwd:match("^(.+)/[^/]+$")
  local ext = is_win and ".exe" or ""
  local candidates = {}
  if parent then
    candidates[#candidates + 1] = parent .. "/dsh-uml-viewer/target/release/uml-viewer" .. ext
    candidates[#candidates + 1] = parent .. "/dsh-uml-viewer/target/debug/uml-viewer" .. ext
  end
  candidates[#candidates + 1] = "../dsh-uml-viewer/target/release/uml-viewer" .. ext
  candidates[#candidates + 1] = "../dsh-uml-viewer/target/debug/uml-viewer" .. ext

  for _, cand in ipairs(candidates) do
    local native = norm_native(cand)
    if file_exists(native) then return native end
  end

  local probe_cmd = is_win and "where uml-viewer.exe 2>nul" or "command -v uml-viewer 2>/dev/null"
  local handle = io.popen(probe_cmd)
  if handle then
    local line = handle:read("*l")
    handle:close()
    if line then
      local trimmed = norm_native(line:gsub("%s+$", ""))
      if file_exists(trimmed) then return trimmed end
    end
  end
  return nil
end

-- 调用本机 uml-viewer ir 生成临时 IR 并返回文本与 stderr，随后清理临时文件。
function M.run_uml_viewer_ir(bin, policy_path, root_dir)
  local is_win = package.config:sub(1, 1) == "\\"
  local tmp_dir = "tmp"
  if not lfs.attributes(tmp_dir) then lfs.mkdir(tmp_dir) end
  local tag = tostring(os.time()) .. "_" .. tostring(math.floor(os.clock() * 1000000))
  local tmp_ir = tmp_dir .. "/arch_policy_ir_" .. tag .. ".edn"
  local tmp_err = tmp_dir .. "/arch_policy_ir_" .. tag .. ".err"
  local policy_arg = policy_path or "policy.edn"
  local root_arg = root_dir or "."

  local cmd
  if is_win then
    local w_bin = bin:gsub("/", "\\")
    local w_ir = tmp_ir:gsub("/", "\\")
    local w_err = tmp_err:gsub("/", "\\")
    cmd = string.format('""%s" ir "%s" "%s" --root "%s" >nul 2>"%s""', w_bin, policy_arg, w_ir, root_arg, w_err)
  else
    cmd = string.format('"%s" ir "%s" "%s" --root "%s" >/dev/null 2>"%s"', bin, policy_arg, tmp_ir, root_arg, tmp_err)
  end

  local ok = os.execute(cmd)
  local ir_file = io.open(tmp_ir, "rb")
  local err_file = io.open(tmp_err, "rb")
  local ir_text = ir_file and ir_file:read("*a") or nil
  local err_text = err_file and err_file:read("*a") or ""
  if ir_file then ir_file:close() end
  if err_file then err_file:close() end
  os.remove(tmp_ir)
  os.remove(tmp_err)

  local success = (ok == true or ok == 0) and ir_text ~= nil
  return success, ir_text, err_text
end

return M
