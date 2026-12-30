local Dst = require("tests.support.dst")
local Spec = require("tests.support.dst_spec")
local Fixed = { MANIFEST = "specs/dst/manifest.json" }

function Fixed.pin(trace)
  local verified = Dst.replay(trace)
  assert(verified.failure_id, "只接受可复现的失败轨迹")
  return {
    version = verified.version, seed = verified.seed, initial = verified.initial,
    events = verified.events, choices = verified.choices,
  }
end

local function token(value)
  return type(value) == "string" and value:match("^[%w_.%-]+$")
end

function Fixed.plan(domain, path)
  local entries = {}
  for id, entry in pairs(Dst.read(path or Fixed.MANIFEST)) do
    assert(token(id) and token(entry.domain), "固定回归标识或域无效")
    assert(type(entry.path) == "string" and #entry.path > 0, "缺少固定回归路径: " .. id)
    assert(math.type(entry.assertions) == "integer" and entry.assertions > 0, "固定回归断言数无效: " .. id)
    if not domain or domain == entry.domain then
      entry.id = id
      entries[#entries + 1] = entry
    end
  end
  assert(#entries > 0, "没有命中固定回归种子")
  table.sort(entries, function(left, right) return left.id < right.id end)
  return entries
end

function Fixed.run(entry, on_step)
  local seed = Dst.read(entry.path)
  assert(seed.version == Spec.VERSION and seed.choices, "缺少固定调度或版本不符: " .. entry.id)
  local trace = Dst.run(seed, on_step)
  assert(trace.assertions > 0, "未执行断言: " .. entry.id)
  assert(#trace.choices <= #seed.choices, "固定调度不完整: " .. entry.id)
  assert(trace.failure_id or trace.assertions == entry.assertions, "固定回归断言数不符: " .. entry.id)
  return trace
end

function Fixed.check(domain, path)
  local report = { executed = 0, assertions = 0, failure_id = false, results = {} }
  for index, entry in ipairs(Fixed.plan(domain, path)) do
    local trace = Fixed.run(entry)
    report.results[index] = {
      id = entry.id, domain = entry.domain, seed = trace.seed, assertions = trace.assertions,
      steps = #trace.choices, failure_id = trace.failure_id,
    }
    report.executed = index
    report.assertions = report.assertions + trace.assertions
    if trace.failure_id then
      report.failure_id, report.trace = trace.failure_id, trace
      break
    end
  end
  return report
end

return Fixed
