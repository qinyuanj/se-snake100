local World = require("tests.support.dst_host")
local Spec = require("tests.support.dst_spec")
local json = require("dkjson")
local Dst = {}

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

local function take(queue, draw, choice)
  local ready, earliest = {}, math.huge
  for index, task in ipairs(queue) do
    if task.at_ms < earliest then earliest, ready = task.at_ms, {} end
    if task.at_ms == earliest then ready[#ready + 1] = index end
  end
  local sampled = draw(1, #ready)
  local rank = choice or sampled
  assert(ready[rank], "调度选择超出同刻候选范围")
  return table.remove(queue, ready[rank]), rank
end

local function dispatch(queue, task, world)
  local result = { at_ms = task.at_ms, op = task.op, event = task.event }
  local ok, delay, operation = coroutine.resume(task.thread, result)
  assert(ok, delay)
  if coroutine.status(task.thread) == "suspended" then
    assert(task.at_ms + delay <= Spec.MAX_MS, "超出虚拟时间上限")
    result.yield_ms = delay
    queue[#queue + 1] = {
      at_ms = task.at_ms + delay, op = operation or "resume", event = task.event, thread = task.thread,
    }
  end
  world:observe(result)
  return result
end

local function check(trace, event, result)
  if result.op ~= "expect" then return end
  trace.assertions = trace.assertions + 1
  if result[event.field] ~= event.value then
    trace.failure_id = "expect:" .. event.id .. ":" .. event.field
  end
end

function Dst.run(spec, on_step)
  Spec.validate(spec)
  local world = World.new(spec.initial, stream(spec.seed))
  local trace = {
    version = Spec.VERSION, initial = copy(spec.initial), seed = spec.seed, nonce = world.nonce,
    events = {}, choices = {}, observations = {}, assertions = 0, failure_id = false,
  }
  local queue, now, draw = {}, 0, stream(spec.seed ~ 0x80000000)
  for index, source in ipairs(spec.events) do
    local event = copy(source)
    trace.events[index] = event
    queue[index] = {
      at_ms = event.at_ms, op = event.op, event = index,
      thread = coroutine.create(function(result)
        if event.op ~= "observe" and event.op ~= "expect" then world:dispatch(event, result) end
      end),
    }
  end
  while #queue > 0 do
    local step = #trace.choices + 1
    local task, rank = take(queue, draw, spec.choices and spec.choices[step])
    trace.choices[step] = rank
    world:advance(task.at_ms - now)
    now = task.at_ms
    trace.observations[step] = dispatch(queue, task, world)
    check(trace, trace.events[task.event], trace.observations[step])
    if on_step then on_step(step) end
    if trace.failure_id then break end
  end
  world:close()
  return trace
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
  for _, key in ipairs({ "version", "failure_id", "nonce", "choices", "observations", "assertions" }) do
    if not same(actual[key], trace[key]) then error("调度轨迹不一致: " .. key, 0) end
  end
  return actual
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
