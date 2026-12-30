local World = {}
World.__index = World

local function isolated_environment()
  local modules, env = {}, setmetatable({}, { __index = _G })
  env._G = env
  function env.require(name)
    if not modules[name] then
      local path = assert(package.searchpath(name, "./?.lua"))
      modules[name] = assert(loadfile(path, "t", env))(name)
    end
    return modules[name]
  end
  return env
end

function World.new(initial, random_int)
  local env = isolated_environment()
  local helpers = env.require("tests.support.host_test_helpers")
  local host = env.require("server.gate.api").Host
  local fake = helpers.new_fake_host()
  fake:install()
  local account, store = initial.account_id, fake:account_store()
  store.data[account] = helpers.make_account_record(0, 0, nil, initial.revives)
  local self = setmetatable({
    host = host, fake = fake, store = store, account = account, helpers = helpers,
    goods = env.require("tests.support.server_gate_harness").GoodsCatalog,
    protocol = env.require("common.arena_messages.api").Protocol,
    input_type = env.require("client.gate.api").Input, random_int = random_int,
  }, World)
  helpers.with_gm_enabled(function()
    assert(host.mount(function(lower, upper)
      self.nonce = random_int(lower, upper)
      return self.nonce
    end))
  end)
  self:join()
  return self
end

function World:join()
  local fake = self.fake
  self.player = fake:add_player(fake:make_player(self.account))
  fake:set_player(self.player)
  self.input = self.input_type.new(nil, self.random_int)
  local function send(ok, err, message)
    assert(ok, err)
    self.helpers.send_command(fake, message)
  end
  send(self.input:enter_room())
  send(self.input:select_color(1))
  self.helpers.wait_until_revive_waiting(fake, self.player)
end

function World:advance(delta_ms)
  if delta_ms == 0 then return end
  self.input:advance(delta_ms / 1000)
  self.fake:advance_time(delta_ms / 1000)
end

function World:dispatch(event, observation)
  if event.op == "buy" then
    local ok, err, message = self.input:purchase_request(event.product)
    assert(ok, err)
    observation.request_id = message.request_id
    self.helpers.send_command(self.fake, message)
  elseif event.op == "pay" then
    local raw_id = assert(self.goods.get_raw_id(event.product))
    self.fake.commodity_service:complete_purchase(raw_id, 1, self.player)
  else
    error("未知事件")
  end
end

function World:observe(result)
  local levels = self.store.data[self.account].permanent_levels
  result.SIZE, result.SPEED = levels.SIZE, levels.SPEED
  result.panels = #self.fake.commodity_service.prompt_calls
  result.writes = self.helpers.count_store_calls(self.store, "UpdateAsync", self.account)
  local receipts = self.fake:outbound(self.protocol.CHANNELS.SHOP)
  result.receipts = #receipts
  if #receipts > 0 then
    local latest = assert(self.protocol.decode(receipts[#receipts].payload))
    result.receipt_id, result.ok, result.reason = latest.request_id, latest.ok, latest.reason
  end
end

function World:close()
  self.host.dispose()
  self.fake:uninstall()
end

return World
