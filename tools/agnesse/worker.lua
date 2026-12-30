_G.assert = require("luassert")
local json = require("dkjson")
local factories = {
  purchase = require("tests.support.agnesse_purchase"),
  transaction = require("tests.support.agnesse_transaction"),
  probe = require("tests.agnesse.probe"),
}

local scene, fixture

local function close_scene()
  if fixture and fixture.close then fixture:close() end
  scene, fixture = nil, nil
end

local function dispatch(request)
  if request.op == "shutdown" then
    close_scene()
    return true
  end
  if request.op == "new" then
    close_scene()
    local factory = assert(factories[request.args[1]], "未知夹具")
    fixture, scene = factory(), request.id
    return scene
  end
  assert(scene and request.scene == scene, "Lua 场景已失效")
  local method = assert(fixture[request.op], "未知夹具操作：" .. request.op)
  return method(fixture, table.unpack(request.args))
end

local function answer(request)
  local ok, value = xpcall(dispatch, debug.traceback, request)
  local response = { id = request.id, ok = ok }
  if ok then response.value = value == nil and json.null or value
  else response.error = "LUA_FIXTURE_ERROR: " .. tostring(value) end
  io.write(json.encode(response), "\n")
  io.flush()
end

for line in io.lines() do
  local request, _, err = json.decode(line)
  assert(request, err)
  assert(coroutine.resume(coroutine.create(answer), request))
  if request.op == "shutdown" then break end
end
close_scene()
