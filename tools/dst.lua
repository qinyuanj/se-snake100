local Dst = require("tests.support.dst")
local Fixed = require("tests.support.dst_fixed")
local json = require("dkjson")

local function write_new(path, trace)
  assert(not require("lfs").symlinkattributes(path), "反例必须写入新文件")
  Dst.write(path, trace)
end

local function main(command, input, output, extra, trailing)
  if command == "pin" and input and output and not extra then
    local seed = Fixed.pin(Dst.read(input))
    write_new(output, seed)
    print(json.encode(seed))
    return 0
  end
  if command == "fixed" and not extra then
    local report = Fixed.check(input, output)
    print(json.encode(report))
    return report.failure_id and 1 or 0
  end
  if command == "explore" and input and output and not trailing then
    local report = Dst.explore(Dst.read(input), tonumber(output) or output)
    if extra and report.trace then
      local ok, err = pcall(write_new, extra, report.trace)
      if not ok then report.error = tostring(err) end
    end
    print(json.encode(report))
    if report.error then return 2 end
    return report.failure_id and 1 or 0
  end
  local trace
  if command == "run" and input and output and not extra then
    trace = Dst.run(Dst.read(input))
  elseif command == "shrink" and input and output and not extra then
    trace = Dst.shrink(Dst.read(input))
  elseif command == "replay" and input and not output then
    trace = Dst.replay(Dst.read(input))
  else
    error("用法: lua tools/dst.lua run <场景.json> <轨迹.json> | replay <轨迹.json>"
      .. " | shrink <轨迹.json> <新轨迹.json> | explore <场景.json> <预算> [新反例.json]"
      .. " | pin <缩减轨迹.json> <新种子.json> | fixed [域 [清单.json]]", 0)
  end
  assert(trace.assertions > 0, "未执行断言")
  if command == "shrink" then write_new(output, trace)
  elseif output then Dst.write(output, trace) end
  print(json.encode(trace))
  return trace.failure_id and 1 or 0
end

local ok, code = pcall(main, ...)
if not ok then
  io.stderr:write(tostring(code), "\n")
  os.exit(2)
end
os.exit(code)
