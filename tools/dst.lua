local Dst = require("tests.support.dst")
local json = require("dkjson")
local lfs = require("lfs")

local function main(command, input, output, extra)
  local trace
  if command == "run" and input and output and not extra then
    trace = Dst.run(Dst.read(input))
  elseif command == "shrink" and input and output and not extra then
    assert(not lfs.symlinkattributes(output), "缩减必须写入新文件")
    trace = Dst.shrink(Dst.read(input))
  elseif command == "replay" and input and not output then
    trace = Dst.replay(Dst.read(input))
  else
    error("用法: lua tools/dst.lua run <场景.json> <轨迹.json> | replay <轨迹.json> | shrink <轨迹.json> <新轨迹.json>", 0)
  end
  assert(trace.assertions > 0, "未执行断言")
  if output then Dst.write(output, trace) end
  print(json.encode(trace))
  return trace.failure_id and 1 or 0
end

local ok, code = pcall(main, ...)
if not ok then
  io.stderr:write(tostring(code), "\n")
  os.exit(2)
end
os.exit(code)
