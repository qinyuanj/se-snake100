local Probe = {}
Probe.__index = Probe

function Probe:remember(text)
  self.text = text
  return text
end

function Probe:current()
  return self.text
end

function Probe:query()
  return { { name = "蛇", rank = 7 } }
end

function Probe:do_table(rows)
  return { { "no change", #rows[1] == tonumber(rows[1][2]) and "pass" or "fail" } }
end

function Probe:meet()
  if self.waiting then
    local partner = self.waiting
    self.waiting = nil
    assert(coroutine.resume(partner))
  else
    self.waiting = coroutine.running()
    coroutine.yield()
  end
  return "both arrived"
end

function Probe:set_number(number)
  self.number = number
end

function Probe:below_bound()
  return self.number < 50
end

local function succeed()
  return "ok"
end

Probe.open = succeed
Probe.block = succeed
Probe.ping = succeed
Probe.release = succeed

function Probe:raise_error()
  error("PROBE_INTENTIONAL_ERROR")
end

function Probe:exit_worker()
  os.exit(23)
end

return function()
  return setmetatable({ text = "fresh" }, Probe)
end
