local json = require("dkjson")
local fs = require("tests.support.fs_fixture")
local interpreter = require("tests.support.interpreter")
local seam = require("tools.seam")

local root = fs.repo_root()
local sandbox = root .. "/tmp/dst-" .. tostring({}):gsub("%W", "")
local input, output = sandbox .. "/input.json", sandbox .. "/trace.json"

local function run(...)
  return seam.capture({
    argv = { interpreter.path(), "tools/dst.lua", ... }, cwd = root, tmp_dir = sandbox,
  })
end

describe("DST 独立进程回放", function()
  before_each(function() fs.mkdirp(sandbox) end)
  after_each(function() fs.rmrf(sandbox) end)

  it("零预算、无断言或中途异常均为工具失败，保留中断前的实际执行量", function()
    local spec = {
      seed = 199, initial = { account_id = "interrupt", revives = 0 },
      events = { { at_ms = 0, op = "observe" } },
    }
    local function rejected(budget, reason, seeds, executed, steps, assertions)
      fs.write_file(input, json.encode(spec))
      local code, out = run("explore", input, tostring(budget))
      assert.are.equal(2, code, out)
      local report = assert(json.decode(out))
      assert.matches(reason, report.error)
      assert.are.same({ 199, budget, seeds, executed, steps, assertions },
        { report.seed, report.budget, report.seeds, report.executed, report.steps, report.assertions })
    end
    rejected(0, "预算", {}, 0, 0, 0)
    rejected(1.5, "预算", {}, 0, 0, 0)
    rejected(3, "未执行断言", { 199 }, 1, 1, 0)
    spec.events = {
      { at_ms = 1, op = "buy", product = "SIZE", delay_ms = 120000 },
      { at_ms = 1, op = "disconnect" },
      { at_ms = 2, op = "expect", id = "left", field = "online", value = false },
    }
    rejected(3, "超出虚拟时间上限", { 199, 2418886522 }, 1, 3, 1)
    spec.events[2].at_ms = 2
    spec.events[3].at_ms, spec.events[3].value = 0, true
    rejected(3, "超出虚拟时间上限", { 199 }, 0, 1, 1)
  end)

  it("有界采样在第二个种子发现反例，报告实际量并保存可独立回放的失败", function()
    fs.write_file(input, json.encode({
      seed = 199, initial = { account_id = "sample", revives = 6 },
      events = {
        { at_ms = 0, op = "buy", product = "SIZE" },
        { at_ms = 0, op = "pay", product = "SIZE" },
        { at_ms = 1, op = "expect", id = "unpaid", field = "SIZE", value = 0 },
      },
    }))
    local code, out = run("explore", input, "5", output)
    assert.are.equal(1, code, out)
    local report = assert(json.decode(out))
    assert.are.same({ 199, 5, { 199, 2418886522 }, 2, 6, 2, "expect:unpaid:SIZE" },
      { report.seed, report.budget, report.seeds, report.executed, report.steps, report.assertions, report.failure_id })
    local status, evidence = run("replay", output)
    assert.are.equal(1, status, evidence)
    assert.are.same(report.trace, (json.decode(evidence)))
    assert.are.equal(2418886522, report.trace.seed)
    local passed, summary = run("explore", input, "1")
    assert.are.equal(0, passed, summary)
    assert.are.equal(1, json.decode(summary).executed)
  end)

  it("缩减删除无关输入和让出，保留同刻反序与原失败，另起进程可回放", function()
    fs.write_file(input, json.encode({
      seed = 199, initial = { account_id = "shrink", revives = 6 },
      events = {
        { at_ms = 0, op = "observe" },
        { at_ms = 0, op = "pay", product = "SIZE", delay_ms = 0 },
        { at_ms = 0, op = "buy", product = "SIZE" },
        { at_ms = 1, op = "expect", id = "once", field = "SIZE", value = 0 },
        { at_ms = 2, op = "observe" },
      },
      choices = { 3, 2, 2, 1, 1 },
    }))
    assert.are.equal(1, (run("run", input, output)))
    local original = fs.slurp(output)
    local reduced = sandbox .. "/reduced.json"
    local code, out = run("shrink", output, reduced)
    assert.are.equal(1, code, out)
    local status, result = run("replay", reduced)
    assert.are.equal(1, status, result)
    local trace = assert(json.decode(result))
    assert.are.same({ 199, "expect:once:SIZE", 3, { 2, 1, 1 } },
      { trace.seed, trace.failure_id, #trace.events, trace.choices })
    assert.is_nil(trace.events[1].delay_ms)
    assert.are.same(json.decode(original).events[4], trace.events[3])
    assert.are.equal(2, (run("shrink", output, output)))
    assert.are.equal(original, fs.slurp(output))
    local drift = json.decode(original)
    drift.failure_id = "expect:other:SIZE"
    fs.write_file(input, json.encode(drift))
    local rejected = sandbox .. "/rejected.json"
    local exit, reason = run("shrink", input, rejected)
    assert.are.equal(2, exit, reason)
    assert.matches("failure_id", reason)
    assert.is_false(fs.exists(rejected))
    assert.are.same(drift, (json.decode(fs.slurp(input))))
  end)

  it("有效断言返回成功；未知版本、坏选择和多余选择不得冒充成功", function()
    local spec = {
      seed = 0, initial = { account_id = "valid", revives = 0 },
      events = { { op = "expect", id = "connected", field = "online", value = true, at_ms = 0 } },
    }
    fs.write_file(input, json.encode(spec))
    local code, out = run("run", input, output)
    assert.are.equal(0, code, out)
    local status, result = run("replay", output)
    assert.are.equal(0, status, result)
    assert.is_false(json.decode(result).failure_id)
    local trace = json.decode(out)
    trace.version = 99
    fs.write_file(input, json.encode(trace))
    assert.are.equal(2, (run("replay", input)))
    spec.choices = { 2 }
    fs.write_file(input, json.encode(spec))
    assert.are.equal(2, (run("run", input, output)))
    spec.choices = { 1, 1 }
    fs.write_file(input, json.encode(spec))
    assert.are.equal(2, (run("run", input, output)))
  end)

  it("只接收有限的 JSON 场景，源码、尾随代码、超限调度和空断言都不是通过", function()
    local marker = sandbox .. "/executed"
    local source = ("assert(io.open(%q, 'w')):close(); return {}"):format(marker)
    local base = '{"initial":{"account_id":"safe","revives":6},"seed":1,"events":[{"op":"observe","at_ms":0}]}'
    fs.write_file(input, source)
    assert.are.equal(2, (run("replay", input)))
    assert.is_false(fs.exists(marker))
    for _, body in ipairs({
      source, base .. source, base, base:gsub('"at_ms":0', '"at_ms":999999999'),
      (base:gsub('"observe"', '"expect","id":"empty","field":"bogus"')),
    }) do
      fs.write_file(input, body)
      local code, out = run("run", input, output)
      assert.is_false(fs.exists(marker))
      assert.are.equal(2, code, out)
    end
  end)

  it("落盘并仅凭轨迹复现同一失败、调度选择和每一步观察", function()
    fs.write_file(input, json.encode({
      seed = 197, initial = { account_id = "replay", revives = 6 },
      events = {
        { op = "buy", product = "SIZE", at_ms = 0 },
        { op = "store", outcome = "UNKNOWN", pause_ms = 5, at_ms = 1 },
        { op = "pay", product = "SIZE", at_ms = 2 },
        { op = "expect", id = "twice", field = "SIZE", value = 2, at_ms = 7 },
      },
      choices = { 1, 1, 1, 2 },
    }))
    local code, out = run("run", input, output)
    assert.are.equal(1, code, out)
    local trace = assert(json.decode(assert(fs.slurp(output))))
    assert.are.equal("expect:twice:SIZE", trace.failure_id)
    assert.are.same({ 1, 1, 1, 2, 1 }, trace.choices)
    assert.are.equal("UNKNOWN", trace.observations[4].updates[1].outcome)
    assert(os.remove(input))
    local replay_code, replay_out = run("replay", output)
    assert.are.equal(1, replay_code, replay_out)
    assert.are.same(trace, (json.decode(replay_out)))
    trace.failure_id = "expect:other:SIZE"
    fs.write_file(output, json.encode(trace))
    local drift_code, drift_out = run("replay", output)
    assert.are.equal(2, drift_code, drift_out)
    assert.matches("failure_id", drift_out)
  end)
end)
