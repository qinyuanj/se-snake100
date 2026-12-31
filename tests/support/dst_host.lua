local World = {}
World.__index = World

-- 夹具在隔离环境中动态 require；静态依赖清单由 tools/ci_scope.lua 显式声明。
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

local function attach_storage(world)
  local update = world.store.UpdateAsync
  world.store.UpdateAsync = function(store, key, transform)
    if key ~= world.account then return update(store, key, transform) end
    local fault = table.remove(world.faults, 1) or {}
    if fault.pause_ms then coroutine.yield(fault.pause_ms) end
    store.update_failures = fault.outcome == "BEFORE" and 1 or 0
    store.update_failures_after_write = fault.outcome == "UNKNOWN" and 1 or 0
    local version = store.versions[key]
    local ok, result = pcall(update, store, key, transform)
    local record = store.data[key]
    local levels = record.permanent_levels
    world.first_delta = world.first_delta or (record.processed_leaderboard_delta_order or {})[1]
    local outcome = ok and "OK" or (version == store.versions[key] and "BEFORE" or "UNKNOWN")
    world.history[#world.history + 1] = outcome .. ":" .. levels.SIZE
    world.updates[#world.updates + 1] = {
      outcome = outcome,
      SIZE = levels.SIZE, SPEED = levels.SPEED,
    }
    if not ok then error(result, 0) end
    return result
  end
end

function World.new(initial, random_int)
  local env = isolated_environment()
  local helpers = env.require("tests.support.host_test_helpers")
  local host = env.require("server.gate.api").Host
  local fake = helpers.new_fake_host({ is_studio = true })
  fake:install()
  local account, store = initial.account_id, fake:account_store()
  store.data[account] = helpers.make_account_record(0, 0, nil, initial.revives)
  local archive, archive_id = fake.archive_service, helpers.ARCHIVE_ID.revives
  archive.data[archive_id] = { [account] = initial.revives }
  local self = setmetatable({
    host = host, fake = fake, store = store, account = account, helpers = helpers, faults = {}, updates = {}, history = {},
    goods = env.require("tests.support.server_gate_harness").GoodsCatalog,
    archive = archive, archive_id = archive_id,
    gm_channel = env.require("common.arena_rules.api").DevConfig.GM_CHANNEL,
    gm_seq = 1,
    protocol = env.require("common.arena_messages.api").Protocol,
    input_type = env.require("client.gate.api").Input, random_int = random_int,
  }, World)
  assert(host.mount(function(lower, upper)
    self.nonce = random_int(lower, upper)
    return self.nonce
  end))
  self:join()
  helpers.wait_until_revive_waiting(fake, self.player)
  attach_storage(self)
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
  self.online = true
end

function World:advance(delta_ms)
  if delta_ms == 0 then return end
  local seconds = delta_ms / 1000
  self.input:advance(seconds)
  self.fake:advance_time(seconds)
end

function World:buy(event, observation)
  local player = self.player
  if not self.online then observation.rejected = "offline"; return end
  local modes = self.protocol.REVIVE_MODES
  local revive = event.product == modes.KEEP_REVIVE or event.product == modes.PARADISE_COIN
  local submit = revive and self.input.choose_revive or self.input.purchase_request
  local ok, err, message = submit(self.input, event.product, event.request_id)
  if not ok then observation.rejected = err; return end
  observation.request_id = message.request_id
  if event.drop then observation.dropped = true; return end
  if event.delay_ms then
    local delivered = coroutine.yield(event.delay_ms, "deliver")
    delivered.request_id = message.request_id
  end
  self.helpers.send_command_as(self.fake, player, message)
end

function World:payment(product)
  local player = self.player
  local raw_id = assert(self.goods.get_raw_id(product))
  return function() self.fake.commodity_service:complete_purchase(raw_id, 1, player) end
end

function World:local_player()
  local snapshot = self.helpers.latest_snapshot_any(self.fake, self.player)
  return assert(snapshot and snapshot.local_player, "没有当前玩家的快照")
end

function World:kill()
  self.gm_seq = self.gm_seq + 1
  local message = assert(self.protocol.new_message(self.protocol.MESSAGE_TYPES.GM_COMMAND, self.gm_seq,
    { action = "quick.kill", request_id = "dst-kill-" .. self.gm_seq }))
  self.fake:remote(self.gm_channel).OnServerEvent:Fire(self.player, assert(self.protocol.encode(message)))
end

function World:dispatch(event, observation)
  local player = self.player
  if event.op == "buy" then
    self:buy(event, observation)
  elseif event.op == "store" then
    self.faults[#self.faults + 1] = event
  elseif event.op == "retry_purchase" then
    local ok, status = self.host.retry_pending_purchase(self.account)
    self.retry = tostring(ok) .. ":" .. tostring(status)
  elseif event.op == "fail_projection" then
    self.archive.set_failures[self.archive_id] = event.attempts
  elseif event.op == "retry_board" then
    self.board_retry = self.host.retry_pending_leaderboards()
  elseif event.op == "kill" then
    self:kill()
  elseif event.op == "mark_entity" then
    self.entity = assert(self:local_player().entity_id)
  elseif event.op == "disconnect" then
    if self.online then self.fake:remove_player(player) end
    self.online = false
  elseif event.op == "reconnect" then
    if not self.online then self:join() end
  elseif event.op == "pay" then
    local complete = self:payment(event.product)
    if event.delay_ms then coroutine.yield(event.delay_ms, "callback") end
    complete()
  else
    error("未知事件")
  end
end

local function persistence(world, record, field)
  local function archive_writes()
    local total, ok = 0, 0
    for _, call in ipairs(world.archive.calls) do
      if call.op == "set" and call.id == world.archive_id and call.uid == world.account then
        total = total + 1
        if call.ok then ok = ok + 1 end
      end
    end
    return total, ok
  end
  if field == "write_history" then return table.concat(world.history, ",") end
  if field == "orders" then return table.concat(record.processed_request_order or {}, ",") end
  if field == "retry" then return world.retry end
  if field == "lifetime" then return record.lifetime_revive_count end
  if field == "deltas" then return #(record.processed_leaderboard_delta_order or {}) end
  if field == "board_retry" then return world.board_retry end
  local writes, published = archive_writes()
  if field == "ranked" then return published > 0 end
  if field == "score" then return world.helpers.rank_score(world.fake, "revives", world.account) end
  if field == "projection_writes" then return writes end
  if field == "board_version" then return published end
  if field == "delta_published" then
    local first = world.first_delta
    local deltas = record.processed_leaderboard_deltas or {}
    return first ~= nil and deltas[first] ~= nil
      and world.helpers.rank_score(world.fake, "revives", world.account) == record.lifetime_revive_count
  end
end

local function revive_state(world, field)
  if field == "waiting" then return world:local_player().revive ~= nil end
  if field == "same_entity" then return world:local_player().entity_id == assert(world.entity, "没有已标记的实体") end
  if field == "session_revives" then return world:local_player().session_revive_count end
  if field == "review" then
    local matches = {}
    for _, entry in ipairs(world.host.get_account_errors().purchase) do
      if entry.stage == "post_charge_invalid" and entry.account_id == world.account then
        matches[#matches + 1] = table.concat({ entry.request_id, entry.product, entry.error }, ":")
      end
    end
    return table.concat(matches, ",")
  end
  local receipts = world.fake:outbound(world.protocol.CHANNELS.REVIVE)
  if field == "revive_receipts" then return #receipts end
  local latest = receipts[#receipts]
  if not latest then return nil end
  local result = assert(world.protocol.decode(latest.payload))
  local receipt = table.concat({ result.request_id, result.mode, tostring(result.ok) }, ":")
  return result.reason and receipt .. ":" .. result.reason or receipt
end

local REVIVE_FIELDS = {
  waiting = true, same_entity = true, session_revives = true, review = true, revive_receipts = true, revive_result = true,
}

function World:observe(result, field)
  if #self.updates > 0 then result.updates, self.updates = self.updates, {} end
  local record = self.store.data[self.account]
  if REVIVE_FIELDS[field] then
    result[field] = revive_state(self, field)
  elseif field then
    result[field] = persistence(self, record, field)
  end
  result.online = self.online
  local levels = record.permanent_levels
  result.SIZE, result.SPEED = levels.SIZE, levels.SPEED
  result.panels = #self.fake.commodity_service.prompt_calls
  result.writes = self.helpers.count_store_calls(self.store, "UpdateAsync", self.account)
  local receipts = self.fake:outbound(self.protocol.CHANNELS.SHOP)
  for index = (self.receipts or 0) + 1, #receipts do
    local message = assert(self.protocol.decode(receipts[index].payload))
    result.received = result.received or {}
    result.received[#result.received + 1] = {
      request_id = message.request_id, ok = message.ok, reason = message.reason,
    }
    self.latest = message
  end
  self.receipts, result.receipts = #receipts, #receipts
  if self.latest then
    result.receipt_id, result.ok, result.reason = self.latest.request_id, self.latest.ok, self.latest.reason
  end
end

function World:close()
  self.host.dispose()
  self.fake:uninstall()
end

return World
