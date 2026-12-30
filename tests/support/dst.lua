local World = require("tests.support.dst_host")
local Spec = require("tests.support.dst_spec")
local shrink = require("tests.support.dst_shrink")
local json = require("dkjson")
local Dst = {}
local MAX_SAMPLES = 10000

local function copy(fields)
  local result = {}
  for key, value in pairs(fields) do result[key] = value end
  return result
end

local function stream(seed)
  return function(lower, upper)
    seed = (1664525 * seed + 1013904223) & 0xffffffff
    return lower + ((seed * (upper - lower + 1)) >> 32)
  end
end

local function take(queue, draw, choice, project)
  local ready, earliest = {}, math.huge
  for index, task in ipairs(queue) do
    if task.at_ms < earliest then earliest, ready = task.at_ms, {} end
    if task.at_ms == earliest then ready[#ready + 1] = index end
  end
  local sampled = draw(1, #ready)
  local rank = choice or (project and project(queue, ready)) or sampled
  assert(ready[rank], "调度选择超出同刻候选范围")
  return table.remove(queue, ready[rank]), rank
end

local function resume(queue, thread, result, continuation)
  local ok, delay, operation = coroutine.resume(thread, result)
  assert(ok, delay)
  if coroutine.status(thread) == "dead" then return nil end
  assert(result.at_ms + delay <= Spec.MAX_MS, "超出虚拟时间上限")
  queue[#queue + 1] = {
    at_ms = result.at_ms + delay, op = operation or continuation, event = result.event, thread = thread,
  }
  return delay
end

local function dispatch(queue, task, world, delta_ms, result)
  result.at_ms, result.op, result.event = task.at_ms, task.op, task.event
  if delta_ms > 0 then
    local clock = coroutine.create(function() world:advance(delta_ms) end)
    result.clock_yield_ms = resume(queue, clock, result, "resume_clock")
  end
  local continuation = task.op == "resume_clock" and "resume_clock" or "resume"
  result.yield_ms = resume(queue, task.thread, result, continuation)
  world:observe(result, task.field)
  return result
end

local function error_failure_id(event)
  if event.id then return "error:" .. event.id .. ":" .. tostring(event.field) end
  if event.product then return "error:" .. event.op .. ":" .. tostring(event.product) end
  if event.outcome then return "error:" .. event.op .. ":" .. tostring(event.outcome) end
  return "error:" .. tostring(event.op)
end

local function check(trace, event, result)
  if result.op ~= "expect" then return end
  trace.assertions = trace.assertions + 1
  if result[event.field] ~= event.value then
    trace.failure_id = "expect:" .. event.id .. ":" .. event.field
  end
end

local function enqueue(world, events, trace)
  local queue = {}
  for index, source in ipairs(events) do
    local event = copy(source)
    trace.events[index] = event
    queue[index] = {
      at_ms = event.at_ms, op = event.op, event = index, field = event.field,
      thread = coroutine.create(function(result)
        if event.op ~= "observe" and event.op ~= "expect" then world:dispatch(event, result) end
      end),
    }
  end
  return queue
end

local function drive(world, spec, on_step, project)
  local trace = {
    version = Spec.VERSION, initial = copy(spec.initial), seed = spec.seed, nonce = world.nonce,
    events = {}, choices = {}, observations = {}, assertions = 0, failure_id = false,
  }
  local queue, now, draw = enqueue(world, spec.events, trace), 0, stream(spec.seed ~ 0x80000000)
  while #queue > 0 do
    local step = #trace.choices + 1
    local task, rank = take(queue, draw, spec.choices and spec.choices[step], project)
    trace.choices[step] = rank
    local observation = {}
    trace.observations[step] = observation
    local ok, err = pcall(dispatch, queue, task, world, task.at_ms - now, observation)
    if not ok then
      trace.failure_id = error_failure_id(trace.events[task.event] or task)
      trace.error = tostring(err)
      break
    end
    now = task.at_ms
    check(trace, trace.events[task.event], observation)
    if on_step then on_step(step, trace.assertions) end
    if trace.failure_id then break end
  end
  assert(trace.failure_id or not spec.choices or #spec.choices <= #trace.choices, "存在未执行的调度选择")
  return trace
end

function Dst.open(initial, seed)
  return World.new(initial, stream(seed))
end

local function execute(spec, on_step, project)
  Spec.validate(spec)
  local world = Dst.open(spec.initial, spec.seed)
  local ok, trace = pcall(drive, world, spec, on_step, project)
  world:close()
  if not ok then error(trace, 0) end
  return trace
end

function Dst.run(spec, on_step)
  return execute(spec, on_step)
end

local function same(actual, expected)
  if type(actual) ~= "table" or type(expected) ~= "table" then return actual == expected end
  for key, value in pairs(actual) do
    if not same(value, expected[key]) then return false end
  end
  for key in pairs(expected) do
    if actual[key] == nil then return false end
  end
  return true
end

function Dst.replay(trace)
  assert(trace.version == Spec.VERSION, "不支持的调度轨迹版本")
  local actual = Dst.run(trace)
  for _, key in ipairs({ "version", "failure_id", "error", "nonce", "choices", "observations", "assertions" }) do
    if not same(actual[key], trace[key]) then error("调度轨迹不一致: " .. key, 0) end
  end
  return actual
end

function Dst.shrink(trace)
  local original = Dst.replay(trace)
  assert(original.failure_id, "只能缩减失败轨迹")
  return Dst.replay(shrink(original, execute))
end

local function sample_schedules(spec, report)
  local budget = report.budget
  assert(math.type(budget) == "integer" and budget >= 1 and budget <= MAX_SAMPLES,
    "探索预算须为 1–" .. MAX_SAMPLES .. " 的整数")
  Spec.validate(spec)
  local sample = copy(spec)
  local draw = stream(spec.seed ~ 0x40000000)
  for index = 1, budget do
    report.seeds[index] = sample.seed
    local previous = report.assertions
    local trace = Dst.run(sample, function(_, assertions)
      report.steps = report.steps + 1
      report.assertions = previous + assertions
    end)
    if trace.error then
      report.failure_id, report.trace, report.error = trace.failure_id, trace, trace.error
      return
    end
    report.executed = index
    assert(trace.assertions > 0, "未执行断言")
    if trace.failure_id then
      report.failure_id, report.trace = trace.failure_id, trace
      break
    end
    sample.seed = draw(0, 0xffffffff)
  end
end

function Dst.explore(spec, budget)
  local report = {
    seed = spec.seed, budget = budget, seeds = {}, executed = 0, steps = 0, assertions = 0, failure_id = false,
  }
  local ok, err = pcall(sample_schedules, spec, report)
  if not ok then report.error = tostring(err) end
  return report
end

function Dst.read(path)
  local file = assert(io.open(path, "rb"))
  local raw = file:read(Spec.MAX_BYTES + 1)
  file:close()
  assert(raw and #raw <= Spec.MAX_BYTES, "空轨迹或轨迹过大")
  local data, pos, err = json.decode(raw, 1, json.null)
  assert(not err and type(data) == "table" and not raw:find("%S", pos), "无效的轨迹 JSON")
  return data
end

function Dst.write(path, trace)
  local raw = json.encode(trace)
  local file = assert(io.open(path, "wb"))
  assert(file:write(raw, "\n"))
  assert(file:close())
end

return Dst
