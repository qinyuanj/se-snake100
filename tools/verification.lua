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

function M.plan(paths, event)
  assert(type(paths) == "table", "缺少改动集")
  for index, path in pairs(paths) do
    assert(math.type(index) == "integer" and index >= 1 and index <= #paths, "改动集必须是数组")
    local wrapped = "/" .. path .. "/"
    assert(type(path) == "string" and path:match("%S") and not path:find("[%c:\\]")
      and not wrapped:find("//", 1, true) and not wrapped:find("/%.%.?/"), "非法仓库路径：" .. path)
  end
  local route = scope.classify(event or "pull_request", paths)
  local domain, flags, shared = route.scope, {}, #paths > 0
  for _, path in ipairs(paths) do
    shared = shared and path:match("^common/") ~= nil
    impact(path, flags)
  end
  if shared and (not event or event == "pull_request") then domain = "shared" end
  local full = domain == "full"
  local business = domain ~= "docs" and domain ~= "tools"
  local items = {}
  local function add(id, layer, required, condition)
    items[#items + 1] = {
      id = id, layer = layer, required = required == true,
      reason = (required and "命中：" or "未命中：") .. condition .. "（" .. domain .. "）",
    }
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
  return { version = 1, domain = domain, route = route, items = items, paths = paths }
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

local function discover(directory, visit)
  local count = 0
  for name in require("lfs").dir(directory) do
    if name:match("_test%.lua$") then
      visit(directory .. "/" .. name, name:sub(1, -5))
      count = count + 1
    end
  end
  assert(count > 0, "没有找到测试：" .. directory)
end

function M.resolve(paths, event)
  local plan = M.plan(paths, event)
  local graph, required = scope.new_graph("."), {}
  for _, item in ipairs(plan.items) do required[item.id] = item.required end
  local files = { static = {}, unit = {}, transport = {}, integration = {} }
  for _, name in ipairs({ "lint", "repo_contracts", "ui_contract_guard" }) do
    files.static["tests/native/" .. name .. "_test.lua"] = true
  end
  if required.transport then
    discover("tests/native/slow", function(path) files.transport[path] = true end)
    discover("tests/native", function(path, name)
      if transport[name] then files.transport[path] = true
      elseif not files.static[path] then files.unit[path] = graph.closure(path) end
    end)
  end
  if required.integration then
    local target = plan.route.scope
    discover("tests/integration", function(path)
      if target == "full" or scope.matches_scope(graph.closure(path), target) then files.integration[path] = true end
    end)
    discover("tests/unit/snake", function(path)
      local closure = graph.closure(path)
      if scope.matches_scope(closure, target) then files.unit[path] = closure end
    end)
    files.agnesse = graph.closure("tools/agnesse/worker.lua")
    files.fixed = graph.closure("tools/dst.lua")
  end
  for id, entries in pairs(files) do
    if required[id] then assert(next(entries), "必跑项为空：" .. id) end
  end
  return files
end

if arg and arg[0] and arg[0]:gsub("\\", "/"):match("tools/verification%.lua$") then
  local json = require("dkjson")
  local input = assert(json.decode(io.read("*a")))
  local plan = M.plan(input.paths, input.event)
  if input.expected then assert(M.validate(input.expected, input.paths, input.event), "验证计划不匹配") end
  io.write(json.encode({ plan = plan, files = M.resolve(input.paths, input.event) }))
end

return M
