local fs = require("tests.support.fs_fixture")
local ci_scope = require("tools.ci_scope")

local REPO = fs.repo_root()
local repo_graph_cache = nil
local function get_repo_graph()
  if not repo_graph_cache then repo_graph_cache = ci_scope.new_graph(REPO) end
  return repo_graph_cache
end
-- 进程级唯一沙箱标签：避免嵌套 test 子进程与外层并行分片同时跑本文件时互相清理沙箱。
local PROC_TAG = tostring({}):gsub("[^%w]", "") .. "-" .. tostring(os.getenv("SE_TEST_PROCESS") or "solo"):gsub("[^%w%-]", "_")
describe("ci_scope Fail-Closed 改动范围分类", function()
  local function expect_scope(event_name, files, scope)
    local r = ci_scope.classify(event_name, files, { root = REPO })
    assert.are.same({ scope = scope, reason = r.reason }, r)
    assert.is_string(r.reason)
    assert.is_true(#r.reason > 0)
    assert.is_nil(r.reason:find("\n", 1, true))
  end

  it("docs 纯文档白名单覆盖 docs、任意目录 md 与 evidence，其他等级文件不混入", function()
    expect_scope("pull_request", { "docs/a.md", "AGENTS.md", "CODING_STANDARD.md", "evidence/x.txt" },
      "docs")
    expect_scope("pull_request", { "docs/assets/diagram.svg", "sub/dir/notes.md" },
      "docs")
    expect_scope("pull_request", { "docs/a.md", "tools/deploy.lua" }, "full")
    expect_scope("pull_request", { "docs/a.md", "README.md.bak" }, "full")
  end)

  it("保留目录优先于文档白名单，文档和同端源码混合仍走 full", function()
    for _, path in ipairs({ ".github/a.md", "common/a.md", "data/a.md", "types/a.md",
      "tests/support/a.md", "tests/native/slow/a.md" }) do
      expect_scope("pull_request", { path }, "full")
    end
    expect_scope("pull_request", { "client/a.md", "client/b.lua" },
      "full")
  end)

  it("tools 仅含非执行器核心 tools 与非 slow tests/native，核心执行器与 slow 触发 full", function()
    expect_scope("pull_request", { "tools/deploy.lua", "tests/native/foo_test.lua" },
      "tools")
    local core_tools = {
      "tools/test.lua", "tools/fast_runner.lua", "tools/seam.lua",
      "tools/ci_scope.lua", "tools/lua_scan.lua", "tools/cli.lua",
      "tools/test_pyramid_baseline.txt", "tools/emmylua_baseline.txt",
      "tools/verification_gate.py", "tools/verify_ci.py", "tools/verification.lua",
      "tests/native/repo_contracts_test.lua", "tests/native/shard_runner_test.lua",
    }
    for _, path in ipairs(core_tools) do
      expect_scope("pull_request", { path }, "full")
      expect_scope("pull_request", { "tools/deploy.lua", path }, "full")
    end
    expect_scope("pull_request", { "tests/native/slow/sync_transport_test.lua" },
      "full")
    expect_scope("pull_request", { "tests/native/a_test.lua", "tests/native/slow/deploy_transport_test.lua" },
      "full")
  end)

  it("client/gate/arena 单端目录与闭包纯归属单测各自走对应作用域", function()
    expect_scope("pull_request", { "client/gate/api.lua", "tests/unit/snake/hud_panel_test.lua" },
      "client")
    expect_scope("pull_request", { "server/gate/host.lua", "server/main.lua" },
      "gate")
    expect_scope("pull_request", { "tests/unit/snake/purchase_test.lua", "tests/unit/snake/host_session_test.lua" },
      "gate")
    expect_scope("pull_request", { "server/arena/npc.lua", "tests/unit/snake/collision_test.lua" },
      "arena")
    expect_scope("pull_request", { "tests/integration/npc_test.lua" },
      "arena")
    -- 解耦 fake_host 后，客户端宿主测试与 goods_catalog_test 无需手工白名单即可由静态闭包精准归入对应端。
    expect_scope("pull_request", { "tests/unit/snake/revive_host_test.lua", "tests/unit/snake/hud_host_test.lua" },
      "client")
    expect_scope("pull_request", { "tests/unit/snake/goods_catalog_test.lua" },
      "gate")
  end)

  it("纯静态依赖图自动路由：纯单端新测试自动归单端，跨端、动态或仅 common 均 Fail-Closed 兜底 full", function()
    local sb = REPO .. "/tmp/ci-scope-allowlist-" .. PROC_TAG
    fs.rmrf(sb)
    fs.write_file(sb .. "/client/v.lua", "return {}\n")
    fs.write_file(sb .. "/server/gate/g.lua", "return {}\n")
    fs.write_file(sb .. "/common/arena_rules/r.lua", "return {}\n")
    fs.write_file(sb .. "/tests/unit/snake/new_pure_client_test.lua", 'require("client.v")\n')
    fs.write_file(sb .. "/tests/integration/new_pure_gate_test.lua", 'require("server.gate.g")\n')
    fs.write_file(sb .. "/tests/unit/snake/hud_panel_test.lua", 'require("client.v")\nrequire("server.gate.g")\n')
    fs.write_file(sb .. "/tests/unit/snake/dyn_test.lua", 'local m = "client.v"; require(m .. "")\n')
    fs.write_file(sb .. "/tests/unit/snake/common_only_test.lua", 'require("common.arena_rules.r")\n')
    local r_client = ci_scope.classify("pull_request", { "tests/unit/snake/new_pure_client_test.lua" }, { root = sb })
    local r_gate = ci_scope.classify("pull_request", { "tests/integration/new_pure_gate_test.lua" }, { root = sb })
    local r_drift = ci_scope.classify("pull_request", { "tests/unit/snake/hud_panel_test.lua" }, { root = sb })
    local r_dyn = ci_scope.classify("pull_request", { "tests/unit/snake/dyn_test.lua" }, { root = sb })
    local r_common = ci_scope.classify("pull_request", { "tests/unit/snake/common_only_test.lua" }, { root = sb })
    fs.rmrf(sb)
    assert.are.equal("client", r_client.scope, "纯单端 client 新测试应免白名单自动归 client: " .. tostring(r_client.reason))
    assert.are.equal("gate", r_gate.scope, "纯单端 gate 集成测试应免白名单自动归 gate: " .. tostring(r_gate.reason))
    assert.are.equal("full", r_drift.scope, "新增跨端引用必须升级 full: " .. tostring(r_drift.reason))
    assert.are.equal("full", r_dyn.scope, "动态加载必须 Fail-Closed 升级 full: " .. tostring(r_dyn.reason))
    assert.are.equal("full", r_common.scope, "仅依赖 common 的单测必须兜底 full: " .. tostring(r_common.reason))
  end)

  it("跨端归属单测与混合改动、共享目录、配置与白名单外路径统一兜底 full", function()
    local full_lists = {
      { "tests/integration/real_engine_adapter_test.lua" },
      { "client/a.lua", "server/arena/npc.lua" },
      { "client/a.lua", "server/gate/host.lua" },
      { "server/gate/host.lua", "server/arena/npc.lua" },
      { "client/a.lua", "common/arena_rules/api.lua" },
      { "common/arena_rules/api.lua" },
      { "data/items.json" },
      { "types/EggyAPI.lua" },
      { "tests/support/fake_host.lua" },
      { ".busted" },
      { ".luacheckrc" },
      { ".emmyrc.json" },
      { ".github/workflows/test.yml" },
      { "tools/ci_scope_test_helper.lua", "tools/../client/main.lua" },
      { "README" },
      { "unknown/file.txt" },
    }
    for _, files in ipairs(full_lists) do
      expect_scope("pull_request", files, "full")
    end
    expect_scope("pull_request", { "client\\gate\\api.lua", "client\\main.lua" },
      "client")
  end)

  it("非 PR 事件、空变更列表与未知事件一律 full 全量", function()
    for _, ev in ipairs({ "push", "workflow_dispatch", "schedule", "unknown_event", "" }) do
      expect_scope(ev, { "docs/a.md" }, "full")
    end
    expect_scope("pull_request", {}, "full")
  end)
end)
local json = require("dkjson")
local seam = require("tools.seam")
local interpreter = require("tests.support.interpreter")
local test_mod = require("tools.test")

describe("ci_scope 静态依赖闭包与 matches_scope", function()
  local SANDBOX = REPO .. "/tmp/ci-scope-closure-test-" .. PROC_TAG

  before_each(function()
    fs.rmrf(SANDBOX)
    fs.mkdirp(SANDBOX)
  end)

  after_each(function()
    fs.rmrf(SANDBOX)
  end)

  it("matches_scope 纯表契约：full 全选、uncertain 任意公开作用域 Fail-Closed 选入", function()
    local empty_closure = { client = false, gate = false, arena = false, server = false, uncertain = false }
    assert.is_true(ci_scope.matches_scope(empty_closure, "full"))
    assert.is_false(ci_scope.matches_scope(empty_closure, "client"))
    assert.is_false(ci_scope.matches_scope(empty_closure, "gate"))
    assert.is_false(ci_scope.matches_scope(empty_closure, "arena"))

    local uncertain_closure = { uncertain = true }
    for _, sc in ipairs({ "client", "gate", "arena", "native" }) do
      assert.is_true(ci_scope.matches_scope(uncertain_closure, sc), sc)
    end

    local cross_arena_client = { client = true, server = true, arena = true, gate = false }
    assert.is_true(ci_scope.matches_scope(cross_arena_client, "arena"))
    assert.is_true(ci_scope.matches_scope(cross_arena_client, "gate"))
    assert.is_true(ci_scope.matches_scope(cross_arena_client, "client"))

    local pure_gate = { client = false, server = true, gate = true, arena = true }
    assert.is_true(ci_scope.matches_scope(pure_gate, "gate"))
    assert.is_false(ci_scope.matches_scope(pure_gate, "client"))
  end)

  it("真实仓库 unit 与 integration 测试闭包：client/gate/arena 各取所需且不串纯端", function()
    local unit_files = {}
    for _, dir in ipairs({ "tests/unit/snake", "tests/integration" }) do
      for _, entry in ipairs(seam.list_entries(REPO .. "/" .. dir)) do
        if not entry.dir and entry.name:match("_test%.lua$") then
          unit_files[#unit_files + 1] = dir .. "/" .. entry.name
        end
      end
    end
    table.sort(unit_files)

    local function to_set(list)
      local s = {}
      for _, f in ipairs(list) do s[f:match("([^/]+)$")] = true end
      return s
    end
    local graph = get_repo_graph()
    local cset = to_set(assert(ci_scope.filter_files(unit_files, "client", { root = REPO, graph = graph })))
    local gset = to_set(assert(ci_scope.filter_files(unit_files, "gate", { root = REPO, graph = graph })))
    local aset = to_set(assert(ci_scope.filter_files(unit_files, "arena", { root = REPO, graph = graph })))

    assert.is_true(cset["real_engine_adapter_test.lua"] == true, "client 漏选 real_engine_adapter_test")
    assert.is_true(cset["host_purchase_receipt_test.lua"] == true, "client 漏选 host_purchase_receipt_test")
    assert.is_true(cset["client_adapter_test.lua"] == true)
    assert.is_true(cset["hud_panel_test.lua"] == true)
    assert.is_nil(cset["collision_test.lua"], "client 混入纯 arena collision_test")
    assert.is_nil(cset["npc_test.lua"], "client 混入纯 arena npc_test")
    assert.is_nil(cset["gm_authority_test.lua"], "client 混入纯 gate gm_authority_test")

    assert.is_true(gset["real_engine_adapter_test.lua"] == true, "gate 漏选跨端联调")
    assert.is_true(gset["host_purchase_receipt_test.lua"] == true, "gate 漏选 host_purchase_receipt_test")
    assert.is_true(gset["gm_authority_test.lua"] == true)
    assert.is_true(gset["purchase_test.lua"] == true)
    assert.is_nil(gset["hud_panel_test.lua"], "gate 混入纯 client hud_panel_test")
    assert.is_nil(gset["collision_test.lua"], "gate 混入纯 arena collision_test")

    assert.is_true(aset["collision_test.lua"] == true)
    assert.is_true(aset["npc_test.lua"] == true)
    assert.is_nil(aset["hud_panel_test.lua"], "arena 混入纯 client hud_panel_test")
  end)

  it("沙箱动态拼接 require、变量 require、不可解析模块与 dofile/loadfile 全部 Fail-Closed 选入", function()
    fs.write_file(SANDBOX .. "/client/a.lua", "return { name = 'a' }\n")
    fs.write_file(SANDBOX .. "/server/gate/api.lua", "return { name = 'g' }\n")
    fs.write_file(SANDBOX .. "/server/arena/api.lua", "return { name = 'ar' }\n")
    fs.write_file(SANDBOX .. "/common/x.lua", "return { name = 'c' }\n")
    fs.write_file(SANDBOX .. "/tests/support/dyn_helper.lua", "local m = ...\nrequire(m)\nreturn {}\n")

    local cases = {
      { "concat_test.lua", "local a='client'; local b='a'; require(a .. '.' .. b)\n" },
      { "var_test.lua", "local mod = 'client.a'; require(mod)\n" },
      { "lit_concat_test.lua", "require('client.' .. 'a')\n" },
      { "paren_concat_test.lua", "require(('client.a') .. '')\n" },
      { "missing_mod_test.lua", "require('totally.missing.module_xyz')\n" },
      { "dofile_dyn_test.lua", "local p = 'client/a.lua'; dofile(p)\n" },
      { "loadfile_miss_test.lua", "loadfile('no_such_script_abc.lua')\n" },
      { "indirect_dyn_test.lua", "require('tests.support.dyn_helper')('client.a')\n" },
    }
    for _, item in ipairs(cases) do
      local rel = "tests/unit/snake/" .. item[1]
      fs.write_file(SANDBOX .. "/" .. rel, item[2])
    end
    fs.write_file(SANDBOX .. "/tests/unit/snake/static_client_test.lua",
      "-- require('bogus..dyn') 注释里的动态字样不算调用\nlocal s = \"require(a .. b)\"\nlocal a = require [[client.a]]\nrequire 'client.a'\nlocal b = obj.require(x)\nreturn { a, s }\n")

    local graph = ci_scope.new_graph(SANDBOX)
    for _, item in ipairs(cases) do
      local c = graph.closure("tests/unit/snake/" .. item[1])
      assert.is_true(c.uncertain, item[1] .. " 应标记 uncertain")
      for _, sc in ipairs({ "client", "gate", "arena" }) do
        assert.is_true(ci_scope.matches_scope(c, sc), item[1] .. " 应在 " .. sc .. " 选入")
      end
    end

    local sc = graph.closure("tests/unit/snake/static_client_test.lua")
    assert.is_false(sc.uncertain, "注释/字符串/拼接干扰或长串静态 require 误判: " .. tostring(sc.reason))
    assert.is_true(sc.client)

    local filtered = assert(ci_scope.filter_files({
      "tests/unit/snake/static_client_test.lua",
      "tests/unit/snake/var_test.lua",
    }, "arena", { root = SANDBOX }))
    assert.are.same({ "tests/unit/snake/var_test.lua" }, filtered)

    local fallback = ci_scope.classify("pull_request", { "tests/unit/snake/var_test.lua" }, { root = SANDBOX })
    assert.are.equal("full", fallback.scope)
  end)

  it("公开选测保留间接加载与函数值传参，精确解析字面量别名且不损害外部模块与良性用法", function()
    fs.write_file(SANDBOX .. "/client/view.lua", "return {}\n")
    local indirect = {
      "local r = require; r(mod_name)",
      "pcall(require, mod_name)",
      "xpcall(require, mod_name, debug.traceback)",
      "local f = loadfile; f(path)",
      "local function run(f) return f('client/view.lua') end; run(dofile)",
      "_ENV.require('client.view')",
      "_G . require ('client.view')",
      "_G['re\\113uire']('client.view')",
      "local k = 'require'; _ENV[k]('client.view')",
      "local ls = loadstring; ls(code_str)",
      "load(code_str)()",
      "require('tests.support.dyn_helper')('client.view')",
    }
    local files = {}
    for i, body in ipairs(indirect) do
      files[i] = "tests/unit/snake/indirect_" .. i .. "_test.lua"
      fs.write_file(SANDBOX .. "/" .. files[i], body)
    end
    local expected = { table.unpack(files) }
    files[#files + 1] = "tests/unit/snake/literal_alias_test.lua"
    fs.write_file(SANDBOX .. "/" .. files[#files],
      "local r = require; local v = r('client.view')\nreturn v\n")
    files[#files + 1] = "tests/unit/snake/literal_load_test.lua"
    fs.write_file(SANDBOX .. "/" .. files[#files],
      "return load([[return require('client.view')]])()\n")
    files[#files + 1] = "tests/unit/snake/client_only_test.lua"
    fs.write_file(SANDBOX .. "/" .. files[#files], [[
      -- _G['require']('server.arena.api')
      local text = "local r = require"
      local pure = function() end
      pure("require")
      require('client.view')
      require('lfs'); require('dkjson'); require('luacheck'); require('luacheck.config')
      require('luassert'); require('luassert.util'); require('system')
      local dbg = _ENV["debug"]
      local m = _G["math"].floor(1.2)
      return text, dbg, m
    ]])
    assert.are.same({ table.unpack(expected) }, assert(ci_scope.filter_files(
      { table.unpack(expected) }, "gate", { root = SANDBOX })))
    for _, scope in ipairs({ "client", "gate", "arena" }) do
      local sel = assert(ci_scope.filter_files(files, scope, { root = SANDBOX }))
      for _, rel in ipairs(expected) do
        local found = false
        for _, s in ipairs(sel) do if s == rel then found = true break end end
        assert.is_true(found, scope .. " 漏选间接加载文件 " .. rel)
      end
    end
    local arena_sel = assert(ci_scope.filter_files(files, "arena", { root = SANDBOX }))
    assert.are.same(expected, arena_sel, "arena 不应混入仅依赖 client.view 的字面量别名/静态测试")
    local client_sel = assert(ci_scope.filter_files(files, "client", { root = SANDBOX }))
    assert.are.same(files, client_sel, "client 应选入所有 client 相关与不确定测试")
  end)

  it("client 与 gate 闭包均选中拆分后的客户端购买回执测试", function()
    local files = { "tests/integration/host_purchase_receipt_test.lua" }
    local graph = get_repo_graph()
    assert.are.same(files, assert(ci_scope.filter_files(files, "client", { root = REPO, graph = graph })))
    assert.are.same(files, assert(ci_scope.filter_files(files, "gate", { root = REPO, graph = graph })))
  end)

  it("--scope 与 --shard 正交：先缩全集再分桶不重不漏", function()
    local files = {}
    for _, entry in ipairs(seam.list_entries(REPO .. "/tests/unit/snake")) do
      if not entry.dir and entry.name:match("_test%.lua$") then
        files[#files + 1] = "tests/unit/snake/" .. entry.name
      end
    end
    table.sort(files)
    local scoped = assert(ci_scope.filter_files(files, "client", { root = REPO, graph = get_repo_graph() }))
    assert.is_true(#scoped > 5 and #scoped < #files)

    local buckets = test_mod.plan_global_shards(REPO, scoped, 3)
    local union, seen = {}, {}
    for k = 1, 3 do
      for _, f in ipairs(buckets[k].files) do
        assert.is_nil(seen[f], "scope 分桶重复: " .. f)
        seen[f] = true
        union[#union + 1] = f
      end
    end
    table.sort(union)
    assert.are.same(scoped, union)
  end)
end)

local function run_driver_json(dir, tag, body)
  local driver = dir .. "/driver_" .. tag .. ".lua"
  local src = "package.path = " .. string.format("%q", REPO .. "/?.lua;" .. REPO .. "/?/init.lua;") .. " .. package.path\n"
    .. "local json = require('dkjson')\n" .. body
  fs.write_file(driver, src)
  local code, out = seam.capture({ argv = { interpreter.path(), driver }, cwd = REPO, tmp_dir = dir })
  assert.are.equal(0, code, "子驱动执行失败: " .. tostring(out))
  return assert(json.decode(out))
end

describe("test CLI --scope 与 --shard 参数边界及沙箱筛选", function()
  local SANDBOX = REPO .. "/tmp/ci-scope-runner-test-" .. PROC_TAG

  before_each(function()
    fs.rmrf(SANDBOX)
    fs.mkdirp(SANDBOX)
  end)

  after_each(function()
    fs.rmrf(SANDBOX)
  end)

  it("非法 --scope 与越界/超限 --shard 进程内解析均返回 2 和中文错误，保留真实 CLI 冒烟", function()
    local rt_dir = SANDBOX .. "/rt-arg"
    local cases_src = [[
local test = require("tools.test")
local root = ]] .. string.format("%q", rt_dir) .. [[
local bad_cases = {
  { args = { "--scope", "bogus" }, needle = "--scope" },
  { args = { "--scope=bogus" }, needle = "--scope" },
  { args = { "--scope" }, needle = "--scope" },
  { args = { "--scope=" }, needle = "--scope" },
  { args = { "--scope", "--compact" }, needle = "--scope" },
  { args = { "--scope", "client", "--scope", "gate" }, needle = "--scope" },
  { args = { "--scope=client", "--scope=client" }, needle = "--scope" },
  { args = { "--shard", "0/4" }, needle = "越界" },
  { args = { "--shard", "5/4" }, needle = "越界" },
  { args = { "--shard", "a/4" }, needle = "格式" },
  { args = { "--shard", "1" }, needle = "格式" },
  { args = { "--shard", "1/4/2" }, needle = "格式" },
  { args = { "--shard", "1/10001" }, needle = "越界" },
  { args = { "--shard", "10000/10001" }, needle = "越界" },
  { args = { "--shard", "99999999999999999999999/2" }, needle = "越界" },
  { args = { "--shard", "1/99999999999999999999999" }, needle = "越界" },
  { args = { "--shard", "1.5/4" }, needle = "格式" },
  { args = { "--shard", "1/2", "--", "tests/unit/snake/no_such_explicit_xyz_test.lua" }, needle = "混用" },
  { args = { "--shard", "1/2", "--", "does-not-exist-dir" }, needle = "混用" },
}
local chunks = {}
local fake_err = { write = function(_, s) chunks[#chunks + 1] = tostring(s) return fake_err end }
local real_err = io.stderr
local out = {}
for _, c in ipairs(bad_cases) do
  local args = { "unit" }
  for _, a in ipairs(c.args) do args[#args + 1] = a end
  chunks = {}
  io.stderr = fake_err
  local code = test.main(args, { repo_root = root })
  io.stderr = real_err
  out[#out + 1] = { code = code, err = table.concat(chunks), needle = c.needle }
end
chunks = {}
io.stderr = fake_err
local mix = test.main({ "unit", "--scope", "client", "--", "tests/unit/snake/x.lua" }, { repo_root = root })
io.stderr = real_err
io.stdout:write(json.encode({ cases = out, mix_code = mix }))
]]
    local res = run_driver_json(SANDBOX, "args", cases_src)
    for idx, item in ipairs(res.cases) do
      assert.are.equal(2, item.code, "用例 " .. idx .. " 应退 2: " .. item.err)
      assert.is_not_nil(item.err:find(item.needle, 1, true), "用例 " .. idx .. " 错误信息: " .. item.err)
      assert.is_not_nil(item.err:find("[\228-\233][\128-\191][\128-\191]"), "错误信息应含中文: " .. item.err)
    end
    assert.are.equal(2, res.mix_code)

    local argv_bad = { interpreter.path(), REPO .. "/tools/cli.lua", "test", "unit", "--shard", "10001/10001" }
    local cli_code, cli_out = seam.capture({ argv = argv_bad, cwd = REPO, tmp_dir = SANDBOX })
    assert.are.equal(2, cli_code, cli_out)
    assert.is_not_nil(cli_out:find("越界", 1, true), cli_out)
    local argv_help = { interpreter.path(), REPO .. "/tools/cli.lua", "test", "--help" }
    local hcode, hout = seam.capture({ argv = argv_help, cwd = REPO, tmp_dir = SANDBOX })
    assert.are.equal(0, hcode, hout)
    assert.is_not_nil(hout:find("--scope", 1, true))
    for _, sc in ipairs(ci_scope.SCOPES) do
      assert.is_not_nil(hout:find(sc, 1, true), "usage 缺少作用域 " .. sc)
    end
  end)

  local function write_probe_file(root, rel, req_line, marker_name)
    local marker = root .. "/ran-" .. marker_name .. ".txt"
    fs.write_file(root .. "/" .. rel, table.concat({
      req_line,
      "local f = io.open(" .. string.format("%q", marker) .. ", 'wb')",
      "if f then f:write('1'); f:close() end",
      "describe('" .. marker_name .. "', function()",
      "  it('ok', function() assert.is_true(true) end)",
      "end)",
    }, "\n") .. "\n")
  end

  it("沙箱内空 scope 非零 Fail-Closed、单空桶优雅退 0、scope 与 shard 按标记不重不漏且不写缓存", function()
    local rt = SANDBOX .. "/rt"
    fs.write_file(rt .. "/.busted", [[
return {
  _all = { pattern = "_test", recursive = false, output = "plainTerminal" },
  unit = { ROOT = { "tests/unit/snake" } },
  other = { ROOT = { "tests/native/slow" } },
}
]])
    fs.mkdirp(rt .. "/tools")
    fs.write_file(rt .. "/tools/fast_runner.lua", assert(seam.read_file(REPO .. "/tools/fast_runner.lua")))
    fs.write_file(rt .. "/client/view.lua", "return { side = 'client' }\n")
    fs.write_file(rt .. "/server/gate/mod.lua", "return { side = 'gate' }\n")
    fs.write_file(rt .. "/server/arena/mod.lua", "return { side = 'arena' }\n")
    local names = { "pure_client", "pure_gate", "pure_arena", "dyn_uncertain" }
    write_probe_file(rt, "tests/unit/snake/pure_client_test.lua", 'require("client.view")', "pure_client")
    write_probe_file(rt, "tests/unit/snake/pure_gate_test.lua", 'require("server.gate.mod")', "pure_gate")
    write_probe_file(rt, "tests/unit/snake/pure_arena_test.lua", 'require("server.arena.mod")', "pure_arena")
    write_probe_file(rt, "tests/unit/snake/dyn_uncertain_test.lua", 'local x = "client.view"; require(x .. "")', "dyn_uncertain")

    local rt_empty = SANDBOX .. "/rt-empty"
    fs.write_file(rt_empty .. "/.busted", [[
return {
  _all = { pattern = "_test", recursive = false, output = "plainTerminal" },
  native = { ROOT = { "tests/gate_only" } },
  other = { ROOT = { "tests/native/slow" } },
}
]])
    fs.mkdirp(rt_empty .. "/tools")
    fs.write_file(rt_empty .. "/tools/fast_runner.lua", assert(seam.read_file(REPO .. "/tools/fast_runner.lua")))
    fs.write_file(rt_empty .. "/server/gate/mod.lua", "return { side = 'gate' }\n")
    write_probe_file(rt_empty, "tests/gate_only/only_gate_test.lua", 'require("server.gate.mod")', "only_gate")

    local body = [[
local test = require("tools.test")
local rt = ]] .. string.format("%q", rt) .. [[
local rt_empty = ]] .. string.format("%q", rt_empty) .. [[
local function run_in(rt_dir, lane, extra, no_cache)
  local args = { lane, "--engine", "fast", "--jobs", "1", "--compact" }
  if no_cache ~= false then args[#args + 1] = "--no-cache" end
  for _, a in ipairs(extra or {}) do args[#args + 1] = a end
  local out_chunks = {}
  local fake_out = { write = function(_, s) out_chunks[#out_chunks + 1] = tostring(s) return fake_out end }
  local real_out, real_err = io.stdout, io.stderr
  io.stdout, io.stderr = fake_out, fake_out
  local ok, code = pcall(test.main, args, { repo_root = rt_dir })
  io.stdout, io.stderr = real_out, real_err
  if not ok then error(tostring(code)) end
  return { code = code, out = table.concat(out_chunks) }
end
local r = {}
r.empty_scope = run_in(rt_empty, "native", { "--scope", "client" }, true)
r.empty_scope_shard = run_in(rt_empty, "native", { "--scope", "arena" }, true)
r.empty_bucket = run_in(rt, "unit", { "--scope", "client", "--shard", "200/200" }, true)
r.filter_miss = run_in(rt, "unit", { "--scope", "client", "--", "--filter", "no-such-test-name-xyz" }, false)
local scopes = { "client", "gate", "arena", "full" }
local names = { "pure_client", "pure_gate", "pure_arena", "dyn_uncertain" }
r.matrix = {}
for _, sc in ipairs(scopes) do
  r.matrix[sc] = {}
  for k = 1, 2 do
    for _, n in ipairs(names) do os.remove(rt .. "/ran-" .. n .. ".txt") end
    local rr = run_in(rt, "unit", { "--scope", sc, "--shard", k .. "/2" }, true)
    local m = {}
    for _, n in ipairs(names) do
      local f = io.open(rt .. "/ran-" .. n .. ".txt", "rb")
      if f then m[#m + 1] = n; f:close() end
    end
    table.sort(m)
    r.matrix[sc][k] = { code = rr.code, markers = m, out = rr.out }
  end
end
io.stdout:write(json.encode(r))
]]
    local res = run_driver_json(SANDBOX, "scope_rt", body)

    assert.are_not.equal(0, res.empty_scope.code, "空 scope 不得退 0: " .. res.empty_scope.out)
    assert.is_not_nil(res.empty_scope.out:find("--scope", 1, true), res.empty_scope.out)
    assert.are_not.equal(0, res.empty_scope_shard.code, "空 scope + shard 也必须 Fail-Closed: " .. res.empty_scope_shard.out)
    assert.are.equal(0, res.empty_bucket.code, res.empty_bucket.out)
    assert.is_not_nil(res.empty_bucket.out:find("0 successes / 0 failures / 0 errors / 0 pending", 1, true), res.empty_bucket.out)
    assert.are_not.equal(0, res.filter_miss.code, "不匹配 --filter 的 0 用例不得退 0: " .. res.filter_miss.out)
    assert.is_not_nil(res.filter_miss.out:find("一条用例都没有跑到", 1, true), res.filter_miss.out)
    assert.is_false(fs.exists(rt .. "/.toolcache/test-cache.lua"), "部分过滤跑不得写沙箱缓存")

    local expect_map = {
      client = { "dyn_uncertain", "pure_client" },
      gate = { "dyn_uncertain", "pure_gate" },
      arena = { "dyn_uncertain", "pure_arena" },
      full = { "dyn_uncertain", "pure_arena", "pure_client", "pure_gate" },
    }
    for _, sc in ipairs({ "client", "gate", "arena", "full" }) do
      local counts = {}
      for k = 1, 2 do
        local bucket = res.matrix[sc][k]
        assert.are.equal(0, bucket.code, "scope=" .. sc .. " 桶退出码不符: " .. bucket.out)
        for _, n in ipairs(bucket.markers) do counts[n] = (counts[n] or 0) + 1 end
      end
      for _, n in ipairs(names) do
        local want = 0
        for _, en in ipairs(expect_map[sc]) do if en == n then want = 1 end end
        assert.are.equal(want, counts[n] or 0, string.format("scope=%s 标记 %s 累计执行次数不符", sc, n))
      end
    end
  end)
end)
