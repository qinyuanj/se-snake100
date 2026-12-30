-- 服务端购买纯用例状态机 L3 单测（零 NPC 仿真、零宿主时钟空转，亚秒级覆盖超时、交错、纪元与重试退避）。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeServices = require("tests.support.fake_services")
local GateHarness = require("tests.support.server_gate_harness")

local Persistence = GateHarness.Persistence
local Purchase = GateHarness.Purchase
local GoodsCatalog = GateHarness.GoodsCatalog
local Config, UP, MD, RR = Kernel.Config, Protocol.UPGRADES, Protocol.REVIVE_MODES, Protocol.REJECTION_REASONS
local GOLD_BEANS, PARADISE_COINS = Protocol.CURRENCIES.GOLD_BEANS, Protocol.CURRENCIES.PARADISE_COINS

local function new_builder()
  local cleanups = {}
  return {
    on_cleanup = function(_, fn) cleanups[#cleanups + 1] = fn end,
    run_cleanups = function()
      for i = #cleanups, 1, -1 do cleanups[i]() end
    end,
  }
end

local function bind_store(fn, target)
  return function(...)
    local ok, res = pcall(fn, target, ...)
    if not ok then return false, nil, tostring(res) end
    return true, res, nil
  end
end

local function make_harness(opts)
  opts = opts or {}
  local ds_svc = FakeServices.DataStoreService.new()
  local store = ds_svc:GetDataStore("snake_accounts", "global")
  if opts.levels ~= nil then
    store.data["acc-1"] = { schema_version = Persistence.SCHEMA_VERSION, permanent_levels = opts.levels }
  end
  local pers = Persistence.new({
    account_store = {
      get_async = bind_store(store.GetAsync, store),
      update_async = bind_store(store.UpdateAsync, store),
    },
  })
  assert.is_true(pers:load_account("acc-1"))

  local levels = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 }
  for key, value in pairs(assert(pers:get_account_context("acc-1")).permanent_levels) do levels[key] = value end
  local tick_rate = Config.TICK_RATE
  local card_reduction_ticks = assert(math.tointeger(
    Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.WAIT_REDUCTION_S_PER_LEVEL * tick_rate
  ))
  local wait_ticks = 8 * tick_rate
  local reduced_wait_ticks = wait_ticks - card_reduction_ticks
  local arena_state = {
    waiting = true, entity_id = 1, death_tick = 1, remaining_ticks = wait_ticks,
  }
  local receipts, paid_revives = {}, 0
  local function waiting_matches(entity_id, death_tick)
    return arena_state.waiting and arena_state.entity_id == entity_id and arena_state.death_tick == death_tick
  end
  local arena = {
    validate_purchase = function(_, _, prod)
      local spec = Config.PERMANENT_UPGRADES[prod]
      if spec == nil then return nil end
      local level = levels[prod] or 0
      local ok = arena_state.waiting and level < spec.MAX_LEVELS
      local reason = nil
      if not ok then
        reason = level >= spec.MAX_LEVELS and RR.MAX_LEVEL or RR.INVALID_STATE
      end
      return {
        product = prod, entity_id = arena_state.entity_id, ok = ok, reason = reason,
        level = level, max_level = spec.MAX_LEVELS, at_max_level = level >= spec.MAX_LEVELS,
        cost = spec.PRICE_GOLD_BEANS, currency = GOLD_BEANS,
        revive_remaining_ticks = arena_state.waiting and arena_state.remaining_ticks or nil,
        revive_death_tick = arena_state.waiting and arena_state.death_tick or nil,
      }
    end,
    apply_purchase = function(_, _, prod, _rid, waiting_entity_id, waiting_death_tick)
      local spec = Config.PERMANENT_UPGRADES[prod]
      local level = levels[prod] or 0
      if spec == nil or not arena_state.waiting or level >= spec.MAX_LEVELS then
        return { product = prod, ok = false, reason = RR.INVALID_STATE, level = level }
      end
      level = level + 1
      levels[prod] = level
      local result = { product = prod, ok = true, level = level, at_max_level = level >= spec.MAX_LEVELS }
      if prod == UP.REVIVE_TIME_CARD
        and (waiting_entity_id == nil or waiting_matches(waiting_entity_id, waiting_death_tick))
      then
        arena_state.remaining_ticks = math.max(1, arena_state.remaining_ticks - card_reduction_ticks)
        result.revive_remaining_ticks = arena_state.remaining_ticks
      end
      return result
    end,
    validate_revive = function() return arena_state.waiting and arena_state.entity_id or nil end,
    apply_paid_revive = function(_, _, mode, rid)
      paid_revives = paid_revives + 1
      return { ok = true, account_id = "acc-1", entity_id = arena_state.entity_id, mode = mode, request_id = rid }
    end,
    sync_account_context = function(_, _, ctx, waiting_entity_id, waiting_death_tick)
      local previous_card = levels.REVIVE_TIME_CARD or 0
      for k, v in pairs(ctx.permanent_levels or {}) do levels[k] = v end
      local card_delta = (levels.REVIVE_TIME_CARD or 0) - previous_card
      if card_delta > 0 and arena_state.waiting
        and (waiting_entity_id == nil or waiting_matches(waiting_entity_id, waiting_death_tick))
      then
        arena_state.remaining_ticks = math.max(1, arena_state.remaining_ticks - card_reduction_ticks * card_delta)
      end
      return true
    end,
  }
  local commerce = {
    get_goods_id = function(prod) return GoodsCatalog.get_raw_id(prod) end,
    get_goods_info = function(raw_id)
      if opts.on_get_goods_info then opts.on_get_goods_info(raw_id) end
      if opts.unavailable_raw_id == raw_id then return nil, "not_found" end
      for _, entry in ipairs(GoodsCatalog.list()) do
        if entry.raw_id == raw_id then
          local spec = Config.PERMANENT_UPGRADES[entry.product]
          if spec ~= nil then
            return {
              raw_id = raw_id, is_for_sale = opts.off_sale_raw_id ~= raw_id,
              price = spec.PRICE_GOLD_BEANS, currency = GOLD_BEANS,
            }
          end
          if entry.product == MD.KEEP_REVIVE then
            return {
              raw_id = raw_id, is_for_sale = true,
              price = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS, currency = GOLD_BEANS,
            }
          end
          return {
            raw_id = raw_id, is_for_sale = true,
            price = Config.REVIVE.PARADISE_COIN_REVIVE_PRICE, currency = PARADISE_COINS,
          }
        end
      end
      return nil, "unknown_goods"
    end,
    prompt_purchase = function()
      if opts.on_prompt then return opts.on_prompt() end
      return true
    end,
  }
  local purchase = Purchase.new({
    persistence = pers,
    commerce = commerce,
    arena = arena,
    send_receipt = function(receipt)
      if opts.on_send_receipt then return opts.on_send_receipt(receipt) end
      receipts[#receipts + 1] = receipt
      return true
    end,
  })
  local root_b, player_b = new_builder(), new_builder()
  purchase:mount(root_b)
  purchase:bind_player("acc-1", player_b)
  return {
    purchase = purchase, pers = pers, store = store, receipts = receipts, levels = levels, arena = arena,
    arena_state = arena_state, get_paid_revives = function() return paid_revives end,
    wait_ticks = wait_ticks, reduced_wait_ticks = reduced_wait_ticks,
    player = { UserId = "acc-1" }, root_b = root_b, player_b = player_b,
  }
end

describe("server.gate Purchase Clean Architecture Level 3 纯用例状态机单测", function()
  it("同拍超时和下一拍到期的重试均按账号内请求标识排序，不依赖商品哈希顺序", function()
    for _, ids in ipairs({ { "b", "a" }, { "a", "b" } }) do
      local sent = {}
      local harness = make_harness({ on_send_receipt = function(receipt)
        sent[#sent + 1] = receipt.request_id
        return #sent > 2
      end })
      for index, product in ipairs({ UP.SIZE, UP.SPEED }) do
        assert.is_true(harness.purchase:request_purchase(harness.player, "acc-1", {
          request_id = ids[index], product = product,
        }))
      end
      harness.purchase:advance(15)
      assert.are.same({ "a", "b" }, sent)
      harness.purchase:advance(1)
      assert.are.same({ "a", "b", "a", "b" }, sent)
      harness.purchase:dispose()
    end
  end)

  it("同商品槽位互斥、跨商品与付费复活可并行发起，超时释放后迟到付款仍幂等补入账且重复回调去重", function()
    local h = make_harness()
    local ok, st = h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-size-1", product = UP.SIZE })
    assert.are.same({ true, "pending" }, { ok, st })

    -- 同一商品待付款期间重复开窗必须报 CONFLICT
    local ok_conf, r_conf = h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-size-2", product = UP.SIZE })
    assert.are.same({ false, RR.CONFLICT }, { ok_conf, r_conf })
    assert.are.equal("r-size-2", h.receipts[#h.receipts].request_id)
    assert.are.equal(RR.CONFLICT, h.receipts[#h.receipts].reason)

    -- 不同永久强化与付费复活各自独立，可立即并行开窗
    local ok_speed, st_speed = h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-speed-1", product = UP.SPEED })
    local ok_keep, st_keep = h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-keep-1", mode = MD.KEEP_REVIVE })
    assert.are.same({ true, "pending", true, "pending" }, { ok_speed, st_speed, ok_keep, st_keep })

    -- 单步跳时钟超过 15s（show_time 10s + grace 5s），三个槽位独立超时并各发对应回执
    h.purchase:advance(15.01)
    local timeouts = {}
    for _, r in ipairs(h.receipts) do
      if r.reason == RR.PURCHASE_TIMEOUT then
        timeouts[r.request_id] = r
        assert.is_true(r.ok == false)
      end
    end
    assert.are.same({ "r-keep-1", "r-size-1", "r-speed-1" }, (function()
      local ids = {}
      for id in pairs(timeouts) do ids[#ids + 1] = id end
      table.sort(ids)
      return ids
    end)())
    assert.are.equal(UP.SIZE, timeouts["r-size-1"].product)
    assert.are.equal(UP.SPEED, timeouts["r-speed-1"].product)
    assert.are.equal(MD.KEEP_REVIVE, timeouts["r-keep-1"].mode)

    -- 全部槽位已释放，可立刻发起新购买
    local ok_next, st_next = h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-speed-2", product = UP.SPEED })
    assert.are.same({ true, "pending" }, { ok_next, st_next })

    -- 旧单迟到付款仍能幂等补入账至 1 级，重复回调返回 DUPLICATE 且不加两级
    local raw_size = GoodsCatalog.get_raw_id(UP.SIZE)
    assert.is_true(h.purchase:on_purchase_completed("acc-1", raw_size, 1, h.player))
    assert.are.equal(1, h.levels[UP.SIZE])
    local dup_ok, dup_reason = h.purchase:on_purchase_completed("acc-1", raw_size, 1, h.player)
    assert.are.same({ true, RR.DUPLICATE, 1 }, { dup_ok, dup_reason, h.levels[UP.SIZE] })

    h.purchase:dispose()
  end)

  it("不同槽位独立计算 15s 超时，先到期者释放并发送回执且不影响未到期槽位", function()
    local h = make_harness()
    assert.is_true(h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-size-a", product = UP.SIZE }))
    h.purchase:advance(10)
    assert.is_true(h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-speed-a", product = UP.SPEED }))

    h.purchase:advance(5.01)
    local timeout_ids = {}
    for _, r in ipairs(h.receipts) do
      if r.reason == RR.PURCHASE_TIMEOUT then timeout_ids[r.request_id] = r end
    end
    assert.is_not_nil(timeout_ids["r-size-a"])
    assert.is_nil(timeout_ids["r-speed-a"])
    assert.are.equal(UP.SIZE, timeout_ids["r-size-a"].product)

    -- SIZE 槽位已释放可重复开窗；SPEED 未满 15s 仍拒绝同商品，但不影响其他槽位
    assert.is_true(h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-size-b", product = UP.SIZE }))
    local ok_dup_speed, reason_dup_speed =
      h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-speed-b", product = UP.SPEED })
    assert.are.same({ false, RR.CONFLICT }, { ok_dup_speed, reason_dup_speed })

    h.purchase:advance(9.99)
    local expired = {}
    for _, r in ipairs(h.receipts) do
      if r.reason == RR.PURCHASE_TIMEOUT then expired[r.request_id] = true end
    end
    assert.is_true(expired["r-speed-a"] == true)
    assert.is_nil(expired["r-size-b"])
    h.purchase:dispose()
  end)

  it("完成通知按 goodsId 精确路由对应槽位，两张付费复活共享当次复活互斥组", function()
    local h = make_harness()
    assert.is_true(h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-size", product = UP.SIZE }))
    assert.is_true(h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-speed", product = UP.SPEED }))
    assert.is_true(h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-keep", mode = MD.KEEP_REVIVE }))

    -- 复活互斥组：任一付费复活待确认时另一张付费复活卡报 CONFLICT，但不阻塞永久强化
    local ok_coin, r_coin = h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-coin", mode = MD.PARADISE_COIN })
    assert.are.same({ false, RR.CONFLICT }, { ok_coin, r_coin })
    assert.is_true(h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-magnet", product = UP.MAGNET }))

    -- 完成通知按 goodsId 路由：仅对应商品槽位入账，其余待确认槽位保持
    assert.is_true(h.purchase:on_purchase_completed("acc-1", GoodsCatalog.get_raw_id(UP.SIZE), 1, h.player))
    assert.are.same({ 1, 0, 0 }, { h.levels[UP.SIZE], h.levels[UP.SPEED], h.levels[UP.MAGNET] })
    assert.is_true(h.purchase:on_purchase_completed("acc-1", GoodsCatalog.get_raw_id(UP.SPEED), 1, h.player))
    assert.are.same({ 1, 1, 0, 0 }, { h.levels[UP.SIZE], h.levels[UP.SPEED], h.levels[UP.MAGNET], h.get_paid_revives() })

    -- 永久强化待确认不阻塞付费复活；两张付费复活共享槽位，一张完成后另一张可立即发起
    assert.is_true(h.purchase:on_purchase_completed("acc-1", GoodsCatalog.get_raw_id(MD.KEEP_REVIVE), 1, h.player))
    assert.are.equal(1, h.get_paid_revives())
    assert.is_true(h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-coin-3", mode = MD.PARADISE_COIN }))
    local ok_keep_after, r_keep_after =
      h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-keep-after", mode = MD.KEEP_REVIVE })
    assert.are.same({ false, RR.CONFLICT }, { ok_keep_after, r_keep_after })

    -- 未知 goodsId 不误路由到任何槽位
    local ok_stray, r_stray = h.purchase:on_purchase_completed("acc-1", GoodsCatalog.get_raw_id(UP.REVIVE_TIME_CARD), 1, h.player)
    assert.are.same({ false, "no_pending_purchase" }, { ok_stray, r_stray })
    h.purchase:dispose()
  end)

  it("付费复活组超时释放发送对应 mode 回执并允许切换另一复活方式，离场清理释放全部槽位", function()
    local h = make_harness()
    assert.is_true(h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-keep-to", mode = MD.KEEP_REVIVE }))
    assert.is_true(h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-size-to", product = UP.SIZE }))
    h.purchase:advance(15.01)
    local timeout_by_id = {}
    for _, r in ipairs(h.receipts) do
      if r.reason == RR.PURCHASE_TIMEOUT then timeout_by_id[r.request_id] = r end
    end
    assert.are.equal(MD.KEEP_REVIVE, timeout_by_id["r-keep-to"].mode)
    assert.are.equal(UP.SIZE, timeout_by_id["r-size-to"].product)
    assert.is_true(h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-coin-after", mode = MD.PARADISE_COIN }))
    assert.is_true(h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-speed-after", product = UP.SPEED }))

    assert.is_true(h.purchase:cancel_pending("acc-1"))
    -- 离场清理释放全部槽位，恢复会话后可立即重新发起同商品
    local player2_b = new_builder()
    h.purchase:bind_player("acc-1", player2_b)
    assert.is_true(h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-coin-rejoin", mode = MD.PARADISE_COIN }))
    assert.is_true(h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-speed-rejoin", product = UP.SPEED }))
    h.purchase:dispose()
  end)

  it("预检协程让出交错期间同商品并发请求被拒、跨商品可受理，换纪元后旧协程恢复不得污染新会话", function()
    local yield_once = true
    local h = make_harness({
      on_get_goods_info = function()
        if yield_once then
          yield_once = false
          coroutine.yield("precheck")
        end
      end,
    })
    local co = coroutine.create(function()
      return h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-yield-1", product = UP.MAGNET })
    end)
    local rok, tag = coroutine.resume(co)
    assert.are.same({ true, "precheck", "suspended" }, { rok, tag, coroutine.status(co) })

    -- 同一纪元让出期间同商品并发第二笔必须报 CONFLICT，不同商品可并行受理
    local ok_mid, reason_mid = h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-mid", product = UP.MAGNET })
    assert.are.same({ false, RR.CONFLICT }, { ok_mid, reason_mid })
    local ok_other, st_other = h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-other", product = UP.SPEED })
    assert.are.same({ true, "pending" }, { ok_other, st_other })

    -- 模拟离场清理旧纪元并重绑新纪元
    h.player_b.run_cleanups()
    local player2_b = new_builder()
    h.purchase:bind_player("acc-1", player2_b)
    local prev_count = #h.receipts
    local rok2, res2 = coroutine.resume(co)
    assert.are.same({ true, false, prev_count }, { rok2, res2, #h.receipts })

    -- 新纪元仍可正常发起并完成购买
    local ok_new, st_new = h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-after-rejoin", product = UP.SPEED })
    assert.are.same({ true, "pending" }, { ok_new, st_new })
    assert.is_true(h.purchase:on_purchase_completed("acc-1", GoodsCatalog.get_raw_id(UP.SPEED), 1, h.player))
    assert.are.equal(1, h.levels[UP.SPEED])

    h.purchase:dispose()
  end)

  it("持久化写失败落入 retry 队列，retry_pending 补写成功后已结算 request_id 幂等去重", function()
    local h = make_harness()
    assert.is_true(h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-retry-1", product = UP.SNAKE_BODY }))
    h.store.update_failures = 4
    local c_ok = h.purchase:on_purchase_completed("acc-1", GoodsCatalog.get_raw_id(UP.SNAKE_BODY), 1, h.player)
    assert.are.same({ false, 0 }, { c_ok, h.levels[UP.SNAKE_BODY] })

    h.store.update_failures = 0
    local ret_ok, ret_st = h.purchase:retry_pending("acc-1")
    assert.are.same({ true, "completed", 1 }, { ret_ok, ret_st, h.levels[UP.SNAKE_BODY] })

    local replay_ok, replay_st = h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-retry-1", product = UP.SNAKE_BODY })
    assert.are.same({ true, RR.DUPLICATE, 1 }, { replay_ok, replay_st, h.levels[UP.SNAKE_BODY] })

    h.purchase:dispose()
  end)

  it("目录巡检、停售预检拦截、付费复活入账与回执 Outbox 指数退避补发", function()
    local fail_send = true
    local sent_count = 0
    local h = make_harness({
      off_sale_raw_id = GoodsCatalog.get_raw_id(UP.MAGNET),
      on_send_receipt = function(receipt)
        if fail_send and receipt.ok == true then return false, "transient_send_error" end
        sent_count = sent_count + 1
        return true
      end,
    })

    local unavailable = h.purchase:check_catalog()
    assert.is_true(unavailable[UP.MAGNET] == true)
    assert.is_nil(unavailable[UP.SIZE])

    -- 停售商品预检失败立即拒绝，不占用待付款槽位
    local ok_off, r_off = h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-off", product = UP.MAGNET })
    assert.are.same({ false, RR.NOT_FOR_SALE }, { ok_off, r_off })

    -- 付费复活可紧接发起并扣费成功；回执首推失败后经 advance 退避补发
    assert.is_true(h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-rev-1", mode = MD.PARADISE_COIN }))
    assert.is_true(h.purchase:on_purchase_completed("acc-1", GoodsCatalog.get_raw_id(MD.PARADISE_COIN), 1, h.player))
    assert.are.equal(1, h.get_paid_revives())

    local before_retry = sent_count
    fail_send = false
    h.purchase:advance(1.01)
    assert.are.equal(before_retry + 1, sent_count)

    h.purchase:dispose()
  end)

  it("两种付费复活超时回执共用互斥槽但各自保留退避重试，先超时回执不被后一个超时删除", function()
    local blocked, sent_count, sent = true, 0, {}
    local h = make_harness({
      on_send_receipt = function(receipt)
        if blocked then return false, "offline" end
        sent_count = sent_count + 1
        sent[sent_count] = receipt
        return true
      end,
    })
    assert.is_true(h.purchase:request_purchase(
      h.player, "acc-1", { request_id = "r-keep-timeout", mode = MD.KEEP_REVIVE }
    ))
    h.purchase:advance(15.01)
    assert.is_true(h.purchase:request_purchase(
      h.player, "acc-1", { request_id = "r-coin-timeout", mode = MD.PARADISE_COIN }
    ))
    h.purchase:advance(15.01)
    blocked = false
    h.purchase:advance(10)
    local ids = {}
    for i = 1, #sent do ids[i] = sent[i].request_id end
    table.sort(ids)
    assert.are.same({ "r-coin-timeout", "r-keep-timeout" }, ids)
    h.purchase:dispose()
  end)

  it("减时卡离开当次复活等待后仍永久加级并持久化，超时释放后的迟到幂等补入账不转人工复核", function()
    local raw_card = GoodsCatalog.get_raw_id(UP.REVIVE_TIME_CARD)
    for _, expired in ipairs({ false, true }) do
      local h = make_harness()
      local ok, st = h.purchase:request_purchase(
        h.player, "acc-1", { request_id = "r-card-state-free", product = UP.REVIVE_TIME_CARD }
      )
      assert.are.same({ true, "pending" }, { ok, st })
      if expired then
        h.purchase:advance(15.01)
        local timeout = h.receipts[#h.receipts]
        assert.are.same({ request_id = "r-card-state-free", reason = RR.PURCHASE_TIMEOUT, ok = false }, {
          request_id = timeout.request_id, reason = timeout.reason, ok = timeout.ok,
        })
      end

      -- 模拟倒计时归零自动免费复活或通过其他方式复活后离开当次等待
      h.arena_state.waiting = false
      assert.is_true(h.purchase:on_purchase_completed("acc-1", raw_card, 1, h.player))
      local receipt = h.receipts[#h.receipts]
      assert.are.same({ request_id = "r-card-state-free", product = UP.REVIVE_TIME_CARD, ok = true, level = 1, max_level = 99 }, {
        request_id = receipt.request_id, product = receipt.product, ok = receipt.ok,
        level = receipt.level, max_level = receipt.max_level,
      })
      assert.is_nil(receipt.revive_remaining_ticks)
      assert.are.equal(1, h.store.data["acc-1"].permanent_levels.REVIVE_TIME_CARD)
      assert.are.equal(1, h.levels.REVIVE_TIME_CARD)
      assert.are.equal(0, #h.purchase:get_errors())

      local dup_ok, dup_reason = h.purchase:on_purchase_completed("acc-1", raw_card, 1, h.player)
      assert.are.same({ true, RR.DUPLICATE, 1 }, {
        dup_ok, dup_reason, h.store.data["acc-1"].permanent_levels.REVIVE_TIME_CARD,
      })
      assert.are.equal(0, h.get_paid_revives())
      h.purchase:dispose()
    end
  end)

  it("减时卡仍在当次复活等待态到账立即升一级并实时重算扣减当前剩余等待拍数", function()
    local h = make_harness()
    assert.is_nil(h.arena.validate_purchase(nil, "acc-1", UP.SIZE).reason)
    assert.are.equal(240, h.arena_state.remaining_ticks)
    assert.is_true(h.purchase:request_purchase(
      h.player, "acc-1", { request_id = "r-card-waiting", product = UP.REVIVE_TIME_CARD }
    ))
    assert.is_true(h.purchase:on_purchase_completed(
      "acc-1", GoodsCatalog.get_raw_id(UP.REVIVE_TIME_CARD), 1, h.player
    ))
    local receipt = h.receipts[#h.receipts]
    assert.are.same({
      request_id = "r-card-waiting", product = UP.REVIVE_TIME_CARD, ok = true, level = 1, max_level = 99,
      revive_remaining_ticks = 90,
    }, {
      request_id = receipt.request_id, product = receipt.product, ok = receipt.ok, level = receipt.level,
      max_level = receipt.max_level, revive_remaining_ticks = receipt.revive_remaining_ticks,
    })
    assert.are.equal(90, h.arena_state.remaining_ticks)
    assert.are.equal(1, h.store.data["acc-1"].permanent_levels.REVIVE_TIME_CARD)
    assert.are.equal(1, h.levels.REVIVE_TIME_CARD)
    assert.are.equal(0, #h.purchase:get_errors())
    h.purchase:dispose()
  end)

  it("减时卡上一轮请求在已开始的下一轮等待到账不改变该轮剩余等待，仍持久化并提升等级", function()
    local h = make_harness()
    local raw_card = GoodsCatalog.get_raw_id(UP.REVIVE_TIME_CARD)
    assert.is_true(h.purchase:request_purchase(
      h.player, "acc-1", { request_id = "r-card-round-a", product = UP.REVIVE_TIME_CARD }
    ))
    -- 上一轮请求尚未到账时已自动复活并进入下一轮等待：新实体与新阵亡拍，等待仍有 300 拍。
    h.arena_state.entity_id, h.arena_state.death_tick = 2, 2
    h.arena_state.remaining_ticks = 300
    assert.is_true(h.purchase:on_purchase_completed("acc-1", raw_card, 1, h.player))
    local receipt = h.receipts[#h.receipts]
    assert.are.same({
      request_id = "r-card-round-a", product = UP.REVIVE_TIME_CARD, ok = true, level = 1, max_level = 99,
    }, {
      request_id = receipt.request_id, product = receipt.product, ok = receipt.ok, level = receipt.level,
      max_level = receipt.max_level,
    })
    assert.is_nil(receipt.revive_remaining_ticks)
    assert.are.equal(300, h.arena_state.remaining_ticks)
    assert.are.equal(1, h.store.data["acc-1"].permanent_levels.REVIVE_TIME_CARD)
    assert.are.equal(1, h.levels.REVIVE_TIME_CARD)
    assert.are.equal(0, #h.purchase:get_errors())
    h.purchase:dispose()
  end)

  it("减时卡到账时已达满级上限仍转复核账本且绝不超上限加级", function()
    local card_max = Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.MAX_LEVELS
    local h = make_harness({ levels = { REVIVE_TIME_CARD = card_max - 1 } })
    assert.are.equal(card_max - 1, h.levels.REVIVE_TIME_CARD)
    assert.is_true(h.purchase:request_purchase(
      h.player, "acc-1", { request_id = "r-card-maxed", product = UP.REVIVE_TIME_CARD }
    ))
    h.levels.REVIVE_TIME_CARD = card_max
    assert.is_true(h.pers:update_account("acc-1", function(rec)
      rec.permanent_levels.REVIVE_TIME_CARD = card_max
      return rec
    end))

    local ok_done, reason = h.purchase:on_purchase_completed(
      "acc-1", GoodsCatalog.get_raw_id(UP.REVIVE_TIME_CARD), 1, h.player
    )
    assert.are.same({ false, RR.MAX_LEVEL }, { ok_done, reason })
    local receipt = h.receipts[#h.receipts]
    assert.are.same({ request_id = "r-card-maxed", product = UP.REVIVE_TIME_CARD, ok = false, reason = RR.MAX_LEVEL, level = 99, max_level = 99 }, {
      request_id = receipt.request_id, product = receipt.product, ok = receipt.ok, reason = receipt.reason,
      level = receipt.level, max_level = receipt.max_level,
    })
    assert.are.equal(99, h.store.data["acc-1"].permanent_levels.REVIVE_TIME_CARD)
    assert.are.equal(99, h.levels.REVIVE_TIME_CARD)
    assert.is_nil(h.store.data["acc-1"].processed_requests["r-card-maxed"])
    local errors = h.purchase:get_errors()
    assert.are.equal(1, #errors)
    assert.are.same({ stage = "persist_rejected", request_id = "r-card-maxed", error = RR.MAX_LEVEL }, {
      stage = errors[1].stage, request_id = errors[1].request_id, error = errors[1].error,
    })
    h.purchase:dispose()
  end)

  it("两种付费复活离开当次复活等待后的迟到付款仍入复核账本且不触发二次复活", function()
    for _, mode in ipairs({ MD.KEEP_REVIVE, MD.PARADISE_COIN }) do
      local h = make_harness()
      assert.is_true(h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-paid-late", mode = mode }))
      h.arena_state.waiting = false
      local ok_done, reason = h.purchase:on_purchase_completed(
        "acc-1", GoodsCatalog.get_raw_id(mode), 1, h.player
      )
      assert.are.same({ false, RR.INVALID_STATE }, { ok_done, reason })
      assert.are.equal(0, h.get_paid_revives())
      local receipt = h.receipts[#h.receipts]
      assert.are.same({ request_id = "r-paid-late", mode = mode, ok = false, reason = RR.INVALID_STATE }, {
        request_id = receipt.request_id, mode = receipt.mode, ok = receipt.ok, reason = receipt.reason,
      })
      local errors = h.purchase:get_errors()
      assert.are.equal(1, #errors)
      assert.are.same({ stage = "post_charge_invalid", request_id = "r-paid-late", error = RR.INVALID_STATE }, {
        stage = errors[1].stage, request_id = errors[1].request_id, error = errors[1].error,
      })
      h.purchase:dispose()
    end
  end)
end)
