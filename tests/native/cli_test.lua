local json = require("dkjson")
local fs = require("tests.support.fs_fixture")
local interpreter = require("tests.support.interpreter")
local seam = require("tools.seam")

local REPO = fs.repo_root()

-- 公开命令是封闭集合：路由表、顶层帮助与真实入口三者必须一致。
local EXPECTED_COMMANDS = {
  "test",
  "deploy",
  "sync",
  "docs",
  "editor",
  "smoke",
  "perf",
  "screenshot",
  "emmylua",
  "git-hook-init",
  "worktree-init",
}

local function run_cli(args)
  local argv = { interpreter.path(), REPO .. "/tools/cli.lua" }
  for _, arg in ipairs(args) do argv[#argv + 1] = arg end
  return seam.capture({ argv = argv, cwd = REPO, tmp_dir = REPO .. "/tmp" })
end

-- 进程级唯一沙箱标签：避免并行分片同时运行时互相清理沙箱目录。
local PROC_TAG = tostring({}):gsub("[^%w]", "")
  .. "-" .. tostring(os.getenv("SE_TEST_PROCESS") or "solo"):gsub("[^%w%-]", "_")
local CLI_BATCH_DIR = REPO .. "/tmp/cli-batch-test-" .. PROC_TAG
local SANDBOX = REPO .. "/tmp/cli-zero-case-test-" .. PROC_TAG
local NO_MATCH_FILTER = "__audit_no_case_matches__"
local ZERO_CASES_NOTE = "一条用例都没有跑到"

local function assert_top_help(out)
  assert.matches("用法", out)
  assert.is_not_nil(
    out:find("必须在 se-snake100 仓库根运行。", 1, true),
    "顶层帮助必须提示在 se-snake100 仓库根运行"
  )
  local names = {}
  local command_lines = {}
  local in_commands = false
  local saw_exit_header = false
  for line in out:gmatch("[^\n]+") do
    if line:find("子命令：", 1, true) then
      in_commands = true
    elseif in_commands and line:match("^退出码[:：]") then
      saw_exit_header = true
      break
    elseif in_commands then
      command_lines[#command_lines + 1] = line
    end
  end
  assert.is_true(saw_exit_header, "帮助缺少「退出码」章节头")
  while #command_lines > 0 and command_lines[#command_lines]:match("^%s*$") do
    table.remove(command_lines)
  end
  for _, line in ipairs(command_lines) do
    local name, summary = line:match("^  ([%w%-]+)%s+(%S.*)$")
    assert.is_not_nil(name, "子命令章节存在无法解析的行: " .. line)
    assert.is_not_nil(summary, "子命令摘要为空: " .. line)
    names[#names + 1] = name
  end
  assert.are.same(EXPECTED_COMMANDS, names)
end

-- 单次子进程批量驱动真实 tools/cli.lua 顶层块，验证缺省/-h/--help、全部 11 个子命令帮助与未知子命令。
local cached_cli_batch = nil
local function ensure_cli_batch()
  if cached_cli_batch then return cached_cli_batch end
  fs.rmrf(CLI_BATCH_DIR)
  fs.mkdirp(CLI_BATCH_DIR)
  local driver = CLI_BATCH_DIR .. "/cli_driver.lua"
  local cli_path = REPO .. "/tools/cli.lua"
  fs.write_file(driver, table.concat({
    "package.path = " .. string.format("%q", REPO .. "/?.lua;" .. REPO .. "/?/init.lua;") .. " .. package.path",
    "local json = require('dkjson')",
    "local cli_path = " .. string.format("%q", cli_path),
    "local expected = assert(json.decode(" .. string.format("%q", json.encode(EXPECTED_COMMANDS)) .. "))",
    "local base_path = package.path",
    "local real_out, real_err = io.stdout, io.stderr",
    "local real_io_write, real_print, real_exit = io.write, print, os.exit",
    "local EXIT_TAG = {}",
    "local function run_one(args)",
    "  local chunks = {}",
    "  local sink = {",
    "    write = function(self, ...)",
    "      for i = 1, select('#', ...) do chunks[#chunks + 1] = tostring(select(i, ...)) end",
    "      return self",
    "    end,",
    "  }",
    "  local prev_arg = _G.arg",
    "  local next_arg = { [0] = cli_path }",
    "  for i, v in ipairs(args) do next_arg[i] = v end",
    "  _G.arg = next_arg",
    "  package.path = base_path",
    "  io.stdout, io.stderr = sink, sink",
    "  io.write = function(...) return sink:write(...) end",
    "  print = function(...)",
    "    local parts = {}",
    "    for i = 1, select('#', ...) do parts[i] = tostring(select(i, ...)) end",
    "    sink:write(table.concat(parts, '\\t') .. '\\n')",
    "  end",
    "  os.exit = function(code)",
    "    error({ tag = EXIT_TAG, code = type(code) == 'number' and code or (code == false and 1 or 0) }, 0)",
    "  end",
    "  local chunk, lerr = loadfile(cli_path)",
    "  local ok, res = false, lerr",
    "  if chunk then ok, res = pcall(chunk) end",
    "  io.stdout, io.stderr = real_out, real_err",
    "  io.write, print, os.exit = real_io_write, real_print, real_exit",
    "  package.path = base_path",
    "  _G.arg = prev_arg",
    "  if ok then return { code = 0, out = table.concat(chunks) } end",
    "  if type(res) == 'table' and res.tag == EXIT_TAG then",
    "    return { code = res.code, out = table.concat(chunks) }",
    "  end",
    "  error('CLI 批量驱动异常: ' .. tostring(res))",
    "end",
    "local results = { top = {}, sub = {} }",
    "for _, args in ipairs({ {}, { '--help' }, { '-h' } }) do",
    "  results.top[#results.top + 1] = run_one(args)",
    "end",
    "for _, name in ipairs(expected) do",
    "  results.sub[name] = run_one({ name, '--help' })",
    "end",
    "results.unknown = run_one({ 'not-a-command' })",
    "real_out:write(json.encode(results))",
  }, "\n") .. "\n")
  local code, out = seam.capture({ argv = { interpreter.path(), driver }, cwd = REPO, tmp_dir = CLI_BATCH_DIR })
  fs.rmrf(CLI_BATCH_DIR)
  assert.are.equal(0, code, "CLI 批量驱动失败: " .. tostring(out))
  cached_cli_batch = assert(json.decode(out), "CLI 批量驱动 JSON 解析失败: " .. tostring(out))
  return cached_cli_batch
end

-- 沙箱仓库根：只写 .busted 车道、一个哨兵测试文件与执行器副本，不复制任何生产源码。
local function write_sandbox_repo()
  fs.write_file(SANDBOX .. "/.busted", [[
return {
  _all = { pattern = "_test", recursive = false, output = "plainTerminal" },
  fast = { ROOT = { "tests/native" } },
  slow = { ROOT = { "tests/native/slow" } },
}
]])
  fs.mkdirp(SANDBOX .. "/tools")
  fs.write_file(SANDBOX .. "/tools/fast_runner.lua",
    assert(seam.read_file(REPO .. "/tools/fast_runner.lua")))
  fs.write_file(SANDBOX .. "/tests/native/probe_test.lua", table.concat({
    'describe("sandbox probe", function()',
    '  it("matched case", function() assert.is_true(true) end)',
    "end)",
  }, "\n") .. "\n")
end

-- 单次子进程批量执行 5 个 0 用例 Fail-Closed 沙箱场景，避免重复重建沙箱与 5 次冷启动。
local cached_sandbox_batch = nil
local function ensure_sandbox_batch()
  if cached_sandbox_batch then return cached_sandbox_batch end
  fs.rmrf(SANDBOX)
  fs.mkdirp(SANDBOX)
  write_sandbox_repo()
  local specs = {
    explicit_miss = {
      "fast", "--no-cache", "--compact",
      "--", "tests/native/probe_test.lua", "--filter=" .. NO_MATCH_FILTER,
    },
    lane_miss = {
      "fast", "--no-cache", "--compact", "--jobs", "1",
      "--", "--filter=" .. NO_MATCH_FILTER,
    },
    matched_one = {
      "fast", "--no-cache", "--compact",
      "--", "tests/native/probe_test.lua", "--filter=matched case",
    },
    normal_no_shard = { "fast", "--no-cache", "--compact", "--jobs", "1" },
    empty_shard = { "fast", "--no-cache", "--compact", "--jobs", "1", "--shard", "200/200" },
  }
  local driver = SANDBOX .. "/driver.lua"
  fs.write_file(driver, table.concat({
    "package.path = " .. string.format("%q", REPO .. "/?.lua;" .. REPO .. "/?/init.lua;") .. " .. package.path",
    "local json = require('dkjson')",
    "local test = require('tools.test')",
    "local sandbox = " .. string.format("%q", SANDBOX),
    "local specs = assert(json.decode(" .. string.format("%q", json.encode(specs)) .. "))",
    "local real_out, real_err = io.stdout, io.stderr",
    "local results = {}",
    "for key, args in pairs(specs) do",
    "  local chunks = {}",
    "  local sink = { write = function(self, s) chunks[#chunks + 1] = tostring(s); return self end }",
    "  io.stdout, io.stderr = sink, sink",
    "  local ok, code = pcall(test.main, args, { repo_root = sandbox })",
    "  io.stdout, io.stderr = real_out, real_err",
    "  if not ok then error(key .. ': ' .. tostring(code)) end",
    "  results[key] = { code = type(code) == 'number' and code or 0, out = table.concat(chunks) }",
    "end",
    "real_out:write(json.encode(results))",
  }, "\n") .. "\n")
  local code, out = seam.capture({ argv = { interpreter.path(), driver }, cwd = SANDBOX, tmp_dir = SANDBOX .. "/tmp" })
  fs.rmrf(SANDBOX)
  assert.are.equal(0, code, "沙箱批量驱动失败: " .. tostring(out))
  cached_sandbox_batch = assert(json.decode(out), "沙箱批量驱动 JSON 解析失败: " .. tostring(out))
  return cached_sandbox_batch
end

local function parse_summary(out)
  local successes, failures, errors, pending =
    out:match("(%d+) successe?s? / (%d+) failures? / (%d+) errors? / (%d+) pending")
  return {
    successes = tonumber(successes),
    failures = tonumber(failures),
    errors = tonumber(errors),
    pending = tonumber(pending),
  }
end

describe("CLI", function()
  it("顶层帮助列出全部命令，缺省与 -h 都退出 0", function()
    local batch = ensure_cli_batch()
    for _, res in ipairs(batch.top) do
      assert.are.equal(0, res.code, res.out)
      assert_top_help(res.out)
    end
    -- 保留 1 次真实 lua tools/cli.lua --help 进程入口冒烟。
    local smoke_code, smoke_out = run_cli({ "--help" })
    assert.are.equal(0, smoke_code, smoke_out)
    assert_top_help(smoke_out)
  end)

  it("全部子命令 --help 都从真实入口退出 0 并打印用法", function()
    local batch = ensure_cli_batch()
    for _, name in ipairs(EXPECTED_COMMANDS) do
      local res = batch.sub[name]
      assert.is_table(res, "缺少子命令帮助结果: " .. name)
      assert.are.equal(0, res.code, name .. ": " .. res.out)
      assert.matches("用法", res.out)
    end
  end)

  it("未知子命令退出 2 并报未知子命令", function()
    local batch = ensure_cli_batch()
    assert.are.equal(2, batch.unknown.code)
    assert.matches("未知子命令", batch.unknown.out)
    assert.matches("not%-a%-command", batch.unknown.out)
    -- 保留 1 次真实 lua tools/cli.lua 未知子命令进程冒烟。
    local code, out = run_cli({ "not-a-command" })
    assert.are.equal(2, code)
    assert.matches("未知子命令", out)
    assert.matches("not%-a%-command", out)
  end)
end)

describe("test 子命令 0 用例 Fail-Closed", function()
  -- 样本 1：显式文件 + 不匹配 filter，0 用例必须退非 0。
  it("显式文件加不匹配 filter 的 0 用例退出非 0", function()
    local res = ensure_sandbox_batch().explicit_miss
    assert.are.equal(1, res.code, res.out)
    local sum = parse_summary(res.out)
    assert.are.equal(0, sum.successes, res.out)
    assert.are.equal(0, sum.failures, res.out)
    assert.are.equal(0, sum.errors, res.out)
    assert.is_not_nil(res.out:find(ZERO_CASES_NOTE, 1, true), res.out)
  end)

  -- 样本 2：整车道 --filter 不匹配，0 用例必须退非 0。
  it("整车道不匹配 filter 的 0 用例退出非 0", function()
    local res = ensure_sandbox_batch().lane_miss
    assert.are.equal(1, res.code, res.out)
    local sum = parse_summary(res.out)
    assert.are.equal(0, sum.successes, res.out)
    assert.is_not_nil(res.out:find(ZERO_CASES_NOTE, 1, true), res.out)
  end)

  -- 样本 3：同一批参数下至少 1 条匹配，必须正常退 0 且不打印 0 用例提示。
  it("filter 至少匹配 1 条用例时正常退出 0", function()
    local res = ensure_sandbox_batch().matched_one
    assert.are.equal(0, res.code, res.out)
    local sum = parse_summary(res.out)
    assert.are.equal(1, sum.successes, res.out)
    assert.are.equal(0, sum.failures, res.out)
    assert.are.equal(0, sum.errors, res.out)
    assert.are.equal(0, sum.pending, res.out)
    assert.is_nil(res.out:find(ZERO_CASES_NOTE, 1, true), res.out)
  end)

  -- 样本 4：无 --shard 的正常非空测试保持退 0。
  it("无 --shard 的正常非空测试保持退出 0", function()
    local res = ensure_sandbox_batch().normal_no_shard
    assert.are.equal(0, res.code, res.out)
    local sum = parse_summary(res.out)
    assert.are.equal(1, sum.successes, res.out)
    assert.are.equal(0, sum.failures, res.out)
    assert.are.equal(0, sum.errors, res.out)
    assert.is_nil(res.out:find(ZERO_CASES_NOTE, 1, true), res.out)
  end)

  -- 样本 5：合法 --shard k/N 的空桶（桶内没有文件）继续退 0。
  it("合法 --shard 的空桶继续退出 0", function()
    local res = ensure_sandbox_batch().empty_shard
    assert.are.equal(0, res.code, res.out)
    assert.is_not_nil(res.out:find("0 successes / 0 failures / 0 errors / 0 pending", 1, true), res.out)
  end)
end)
