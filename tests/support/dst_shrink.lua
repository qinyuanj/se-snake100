local function projection(history, indices)
  local order = {}
  for step = #history, 1, -1 do
    local observation = history[step]
    local operations = order[observation.event] or {}
    order[observation.event] = operations
    local steps = operations[observation.op] or {}
    operations[observation.op] = steps
    steps[#steps + 1] = step
  end
  return function(queue, ready)
    local selected, earliest
    for rank, index in ipairs(ready) do
      local task = queue[index]
      local operations = order[indices[task.event]]
      local steps = operations and operations[task.op]
      if steps and #steps > 0 and (not earliest or steps[#steps] < earliest[#earliest]) then
        selected, earliest = rank, steps
      end
    end
    if earliest then table.remove(earliest) end
    return selected
  end
end

local function failed_value(trace)
  local observation = trace.observations[#trace.observations]
  return observation[trace.events[observation.event].field]
end

local function attempt(trace, execute, indices, omit, edited)
  local events = {}
  for position, index in ipairs(indices) do
    local event = trace.events[index]
    if index == edited then
      local simplified = {}
      for key, value in pairs(event) do
        if key ~= omit then simplified[key] = value end
      end
      event = simplified
    end
    events[position] = event
  end
  local spec = { seed = trace.seed, initial = trace.initial, events = events }
  local ok, result = pcall(execute, spec, nil, projection(trace.observations, indices))
  if ok and result.failure_id == trace.failure_id and #result.choices <= #trace.choices
    and failed_value(result) == failed_value(trace) then
    return result
  end
end

local function candidate(trace, execute, first, last)
  local indices = {}
  for index = 1, #trace.events do
    if index < first or index > last then indices[#indices + 1] = index end
  end
  return attempt(trace, execute, indices)
end

local function reduce(trace, execute)
  local target = trace.observations[#trace.observations].event
  local width = #trace.events
  while width > 0 do
    for first = 1, #trace.events, width do
      local last = first + width - 1
      if target < first or target > last then
        local result = candidate(trace, execute, first, last)
        if result then return result end
      end
    end
    width = width // 2
  end
  local indices = {}
  for index = 1, #trace.events do indices[index] = index end
  for index, event in ipairs(trace.events) do
    for _, field in ipairs({ "delay_ms", "pause_ms" }) do
      if event[field] then
        local result = attempt(trace, execute, indices, field, index)
        if result then return result end
      end
    end
  end
end

return function(trace, execute)
  if #trace.events > 1 then
    local alone = attempt(trace, execute, { trace.observations[#trace.observations].event })
    if alone then return alone end
  end
  while true do
    local smaller = reduce(trace, execute)
    if not smaller then return trace end
    trace = smaller
  end
end
