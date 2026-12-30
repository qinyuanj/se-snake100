local World = require("tests.support.dst_host")
local Dst = {}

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
    result.yield_ms = delay
    queue[#queue + 1] = {
      at_ms = task.at_ms + delay, op = operation or "resume", event = task.event, thread = task.thread,
    }
  end
  world:observe(result)
  return result
end

function Dst.run(spec)
  local world = World.new(spec.initial, stream(spec.seed))
  local trace = {
    version = 1, initial = spec.initial, seed = spec.seed, nonce = world.nonce,
    events = spec.events, choices = {}, observations = {}, failure_id = false,
  }
  local queue, now, draw = {}, 0, stream(spec.seed ~ 0x80000000)
  for index, event in ipairs(spec.events) do
    queue[index] = {
      at_ms = event.at_ms, op = event.op, event = index,
      thread = coroutine.create(function(result) world:dispatch(event, result) end),
    }
  end
  while #queue > 0 do
    local step = #trace.choices + 1
    local task, rank = take(queue, draw, spec.choices and spec.choices[step])
    trace.choices[step] = rank
    world:advance(task.at_ms - now)
    now = task.at_ms
    trace.observations[step] = dispatch(queue, task, world)
  end
  world:close()
  return trace
end

return Dst
