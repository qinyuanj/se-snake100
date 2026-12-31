local Protocol = require("common.arena_messages.api").Protocol
local Config = require("common.arena_rules.api").Config
local Host = require("server.gate.api").Host
local Helpers = require("tests.support.host_test_helpers")
local GoodsCatalog = require("tests.support.server_gate_harness").GoodsCatalog

local SHOP = Protocol.CHANNELS.SHOP
local ACCOUNT = "purchase-paid-queue"
local Purchase = {}
Purchase.__index = Purchase

local function resume(task, expected_status)
  local ok, err = coroutine.resume(task)
  assert(ok, err)
  assert(coroutine.status(task) == expected_status, "存储写入没有按预期挂起或恢复")
end

function Purchase:close()
  if self.late_payment then assert(coroutine.close(self.late_payment)) end
  if self.panel then self.panel:dispose() end
  if self.ui then self.ui:dispose() end
  Host.dispose()
  self.fake:uninstall()
end

function Purchase:wait_for_revive()
  Helpers.wait_until_revive_waiting(self.fake, self.player)
end

function Purchase:buy(order_id, product)
  self.serial = self.serial + 1
  Helpers.send_command_as(self.fake, self.player, assert(Protocol.new_message(
    Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, self.serial, { request_id = order_id, product = product }
  )))
end

function Purchase:buy_in_battle_shop(order_id, product)
  local panels = require("client.arena_panels.api")
  self.ui = require("tests.support.fake_ui_factory").new()
  self.panel = panels.RevivePanel.new(self.ui, {
    on_purchase = function(id)
      assert(self.panel:begin_purchase(id, order_id))
      self:buy(order_id, id)
    end,
  }):Init()
  self.panel:Update(Helpers.latest_snapshot_any(self.fake, self.player))
  assert(self.panel:open_battle_shop())
  assert(self.ui.nodes["revive_shop_" .. product .. "_button"]:simulate_click())
end

function Purchase:reopen_shop()
  self.panel:Update(Helpers.latest_snapshot_any(self.fake, self.player))
  assert(self.ui.nodes.revive_open_shop_button:simulate_click())
end

function Purchase:shop_status(product)
  local button = self.ui.nodes["revive_shop_" .. product .. "_button"]
  assert(button:is_effectively_visible())
  return self.panel:view().shop_by_id[product].status_text
end

function Purchase:advance_time(seconds)
  self.fake:advance_time(seconds)
end

function Purchase:revive_times(count)
  local mode = Protocol.REVIVE_MODES.PARADISE_COIN
  for _ = 1, count do
    self:wait_for_revive()
    self.serial = self.serial + 1
    Helpers.send_command_as(self.fake, self.player, assert(Protocol.new_message(
      Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, self.serial, { request_id = "coin-" .. self.serial, mode = mode }
    )))
    self:pay(mode)
    Helpers.advance_snapshots(self.fake)
    assert(not Helpers.latest_snapshot_any(self.fake, self.player).local_player.revive)
  end
end

function Purchase:waiting_seconds()
  local wait = Helpers.latest_snapshot_any(self.fake, self.player).local_player.revive
  return wait and math.ceil(wait.remaining_ticks / Config.TICK_RATE) or 0
end

function Purchase:revive_count()
  return Helpers.latest_snapshot_any(self.fake, self.player).local_player.session_revive_count
end

function Purchase:receipt_at(index)
  local entry = self.fake:outbound(SHOP)[index]
  if not entry then return "missing" end
  assert(entry.player == self.player, "购买回执发给了错误玩家")
  local receipt = assert(Protocol.decode_payload(entry.payload))
  return ("%s:%s:%s"):format(receipt.request_id, tostring(receipt.ok), tostring(receipt.reason or receipt.level))
end

function Purchase:suspend_next_write()
  local original = self.store.UpdateAsync
  self.store.UpdateAsync = function(store, key, transform)
    store.UpdateAsync = original
    coroutine.yield()
    return original(store, key, transform)
  end
end

function Purchase:pay(product)
  self.fake.commodity_service:complete_purchase(assert(GoodsCatalog.get_raw_id(product)), 1, self.player)
end

function Purchase:start_late_payment(product)
  assert(not self.late_payment, "已有挂起付款")
  self.late_payment = coroutine.create(function() self:pay(product) end)
  resume(self.late_payment, "suspended")
end

function Purchase:payment_panels()
  return #self.fake.commodity_service.prompt_calls
end

function Purchase:resume_late_payment()
  resume(assert(self.late_payment), "dead")
  self.late_payment = nil
end

function Purchase:receipt_count()
  return #self.fake:outbound(SHOP)
end

function Purchase:saved_level(product)
  return assert(self.store.data[ACCOUNT].permanent_levels[product], "未知永久强化")
end

function Purchase:saved_orders()
  return table.concat(self.store.data[ACCOUNT].processed_request_order, ",")
end

return function()
  math.randomseed(114, 88)
  local fake = Helpers.new_fake_host()
  local store = fake:account_store()
  store.data[ACCOUNT] = Helpers.make_account_record(0, 0, nil, 6, 0)
  fake:install()
  local fixture = setmetatable({ fake = fake, store = store, serial = 2 }, Purchase)
  local ok, err = xpcall(function()
    Helpers.mount_with_gm()
    fixture.player = fake:add_player(fake:make_player(ACCOUNT))
    Helpers.enter_and_select(fake, fixture.player)
  end, debug.traceback)
  if not ok then
    fixture:close()
    error(err, 0)
  end
  return fixture
end
