local Dst = require("tests.support.dst")
local Fixed = require("tests.support.dst_fixed")
local json = require("dkjson")

local function write_new(path, trace)
  assert(not require("lfs").symlinkattributes(path), "反例必须写入新文件")
  Dst.write(path, trace)
end

local function checked(trace)
  assert(trace.assertions > 0 or trace.error, "未执行断言")
  return trace
end

local function run(input, output)
  local trace = checked(Dst.run(Dst.read(input)))
  Dst.write(output, trace)
  return trace
end

local function replay(input)
  return checked(Dst.replay(Dst.read(input)))
end

local function explore(input, budget, output)
  local report = Dst.explore(Dst.read(input), tonumber(budget) or budget)
  if output and report.trace then
    local ok, err = pcall(write_new, output, report.trace)
    if not ok then report.error = tostring(err) end
  end
  return report
end

local function save(transform)
  return function(input, output)
    local result = transform(Dst.read(input))
    write_new(output, result)
    return result
  end
end

local commands = {
  run = { min = 2, max = 2, execute = run },
  replay = { min = 1, max = 1, execute = replay },
  shrink = { min = 2, max = 2, execute = save(Dst.shrink) },
  pin = { min = 2, max = 2, execute = save(Fixed.pin) },
  explore = { min = 2, max = 3, execute = explore },
  fixed = { min = 0, max = 2, execute = Fixed.check },
}

local function main(command, ...)
  local action, count = commands[command], select("#", ...)
  if not action or count < action.min or count > action.max then
    error("用法: lua tools/dst.lua run <场景.json> <轨迹.json> | replay <轨迹.json>"
      .. " | shrink <轨迹.json> <新轨迹.json> | explore <场景.json> <预算> [新反例.json]"
      .. " | pin <缩减轨迹.json> <新种子.json> | fixed [域 [清单.json]]", 0)
  end
  local result = action.execute(...)
  print(json.encode(result))
  if result.error then return 2 end
  return result.failure_id and 1 or 0
end

local ok, code = pcall(main, ...)
if not ok then
  io.stderr:write(tostring(code), "\n")
  os.exit(2)
end
os.exit(code)
