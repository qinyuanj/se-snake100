local scope = require("tools.ci_scope")
local M = {}

local function impact(path, flags)
  if path:match("^client/") then
    flags.quick = true
    if path:match("^client/arena_panels/") or path:find("layout") or path:match("^client/test/ui/") then
      flags.matrix = true
    end
    if path:find("input") or path:find("window") then flags.pointer, flags.core = true, true end
    if path:find("arena_view") or path:find("core_live") then flags.core = true end
  elseif path:match("^server/gate/") or path == "server/main.lua" then
    flags.quick = true
    if path:match("/purchase%.lua$") or path:match("/persistence%.lua$") then flags.mutation = true end
  elseif path:match("^server/") or path:match("^common/") then
    if path ~= "common/arena_rules/formulas.lua" then flags.core = true end
  elseif path:match("^data/") then
    flags.quick, flags.matrix = true, true
  elseif path:match("^tools/") then
    if path:find("pointer") then flags.pointer = true end
    if path:find("deploy") or path:find("sync") or path:find("editor") or path:find("smoke")
      or path:find("device") or path:find("playtest") then flags.quick = true end
  elseif not (path:match("^docs/") or path:match("%.md$") or path:match("^tests/") or path:match("^specs/")
    or path:match("^%.github/") or path:match("^types/") or path:match("^evidence/") or path:match("^%.")) then
    flags.quick, flags.core, flags.matrix, flags.pointer = true, true, true, true
  end
end

function M.plan(paths, event, root)
  assert(type(paths) == "table", "缺少改动集")
  local count = 0
  for index, path in pairs(paths) do
    count = count + 1
    assert(math.type(index) == "integer" and index >= 1 and index <= #paths, "改动集必须是数组")
    local wrapped = "/" .. path .. "/"
    assert(type(path) == "string" and path:match("%S") and not path:find("[%c:\\]")
      and not wrapped:find("//", 1, true) and not wrapped:find("/%.%.?/"), "非法仓库路径：" .. path)
  end
  assert(count == #paths, "改动集不可有空洞")
  local route = scope.classify(event or "pull_request", paths, { root = root })
  local domain, flags, shared = route.scope, {}, #paths > 0
  for _, path in ipairs(paths) do
    shared = shared and path:match("^common/") ~= nil
    impact(path, flags)
  end
  if shared and (not event or event == "pull_request") then domain = "shared" end
  local full = domain == "full"
  local business = domain ~= "docs" and domain ~= "tools"
  local items, profiles = {}, { edit = {}, precommit = {} }
  local function add(id, layer, required, condition)
    items[#items + 1] = {
      id = id, layer = layer, required = required == true,
      reason = (required and "命中：" or "未命中：") .. condition .. "（" .. domain .. "）",
    }
    if required and (layer == "L0" or layer == "L1" or layer == "L2") then
      if layer ~= "L2" then profiles.edit[#profiles.edit + 1] = id end
      profiles.precommit[#profiles.precommit + 1] = id
      if id == "static" then profiles.precommit[#profiles.precommit + 1] = "emmy" end
    end
  end
  add("static", "L0", true, "每次检查工程契约")
  add("unit", "L1", domain ~= "docs", "非纯文档")
  add("agnesse", "L2", business, "业务规格或全量")
  add("fixed", "L2", business, "固定回归或全量")
  add("integration", "L3", business, "跨模块宿主接线或全量")
  add("dst", "L3", business and domain ~= "client", "共享、服务端或全量")
  add("load", "L3", full or domain == "shared" or domain == "arena", "玩法负载或全量")
  add("transport", "L3", full or domain == "tools", "工具链或全量")
  add("mutation", "special", flags.mutation or event == "schedule", "交易关键守卫或夜间巡检")
  add("tla", "special", false, "已准入模型（当前为空）")
  add("quick", "L4", flags.quick, "宿主、商店、视觉或部署")
  add("core", "L4", flags.core, "玩法、输入或共享协议")
  add("matrix", "L4", flags.matrix, "布局、画幅或素材")
  add("pointer", "L4", flags.pointer, "输入或窗口交互，需人工签核")
  return { version = 1, domain = domain, route = route, items = items, paths = paths, profiles = profiles,
    dst_budget = event == "schedule" and 1024 or 64,
    cold = event ~= nil and event ~= "pull_request" }
end

local function same(actual, expected)
  if type(expected) ~= "table" then return actual == expected end
  if type(actual) ~= "table" then return false end
  for key, value in pairs(expected) do
    if not same(actual[key], value) then return false end
  end
  for key in pairs(actual) do
    if expected[key] == nil then return false end
  end
  return true
end

function M.validate(plan, paths, event)
  return same(plan, M.plan(paths, event))
end

local transport = {
  ci_gate_contract_test = true, ci_scope_test = true, cli_test = true, runner_assert_contract_test = true,
  seam_test = true, shard_runner_test = true, test_cache_test = true,
}

local function discover(root, directory, visit)
  local count = 0
  for name in require("lfs").dir(root .. "/" .. directory) do
    if name:match("_test%.lua$") then
      visit(directory .. "/" .. name, name:sub(1, -5))
      count = count + 1
    end
  end
  assert(count > 0, "没有找到测试：" .. directory)
end

local function manifest(root, group, path)
  group.paths[path] = true
  local file = assert(io.open(root .. "/" .. path, "rb"))
  local text = file:read("a")
  file:close()
  return assert(require("dkjson").decode(text))
end

local function specifications(files, graph)
  files.agnesse = graph.closure("tools/agnesse/worker.lua")
  local pages = manifest(graph.root, files.agnesse, "specs/agnesse/manifest.json")
  assert(next(pages.pages), "规格清单为空")
  files.agnesse.cases = 0
  files.agnesse.paths["specs/agnesse/" .. pages.suite .. ".md"] = true
  for page in pairs(pages.pages) do
    assert(page:match("^[%w_]+[.][%w_.]+$"), "非法规格页：" .. page)
    files.agnesse.paths["specs/agnesse/" .. page:gsub("%.", "/") .. ".md"] = true
    files.agnesse.cases = files.agnesse.cases + 1
  end
  files.fixed = graph.closure("tools/dst.lua")
  local seeds = manifest(graph.root, files.fixed, "specs/dst/manifest.json")
  assert(next(seeds), "固定回归清单为空")
  files.fixed.cases = 0
  for _, seed in pairs(seeds) do
    assert(seed.path:match("^specs/dst/[%w_/-]+%.json$"), "非法固定回归路径")
    files.fixed.paths[seed.path] = true
    files.fixed.cases = files.fixed.cases + 1
  end
end

function M.resolve(paths, event, root)
  root = root or "."
  local plan = M.plan(paths, event, root)
  local graph, required = scope.new_graph(root), {}
  for _, item in ipairs(plan.items) do required[item.id] = item.required end
  local files = { static = {}, unit = {}, transport = {}, integration = {} }
  for _, name in ipairs({ "lint", "repo_contracts", "ui_contract_guard" }) do
    files.static["tests/native/" .. name .. "_test.lua"] = true
  end
  if required.transport then
    discover(root, "tests/native/slow", function(path) files.transport[path] = true end)
    discover(root, "tests/native", function(path, name)
      if transport[name] then files.transport[path] = true
      elseif not files.static[path] then files.unit[path] = graph.closure(path) end
    end)
  end
  if required.integration then
    local target = plan.route.scope
    discover(root, "tests/integration", function(path)
      if target == "full" or scope.matches_scope(graph.closure(path), target) then files.integration[path] = true end
    end)
    discover(root, "tests/unit/snake", function(path)
      local closure = graph.closure(path)
      if scope.matches_scope(closure, target) then files.unit[path] = closure end
    end)
    specifications(files, graph)
  end
  for id, entries in pairs(files) do
    if required[id] then assert(next(entries), "必跑项为空：" .. id) end
  end
  return files, plan
end

if arg and arg[0] and arg[0]:gsub("\\", "/"):match("tools/verification%.lua$") then
  local json = require("dkjson")
  local input = assert(json.decode(io.read("*a")))
  local files, plan = M.resolve(input.paths, input.event, input.root)
  local versions = { _VERSION, require("luassert")._VERSION, json.version, require("lfs")._VERSION,
    require("luacheck")._VERSION }
  io.write(json.encode({ plan = plan, files = files, versions = versions }))
end

return M
