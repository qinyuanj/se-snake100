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
  local pers = Persistence.new({
    account_store = {
      get_async = bind_store(store.GetAsync, store),
      update_async = bind_store(store.UpdateAsync, store),
    },
  })
  assert.is_true(pers:load_account("acc-1"))

  local levels = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 }
  local receipts, paid_revives = {}, 0
  local arena = {
    validate_purchase = function(_, _, prod)
      local spec = Config.PERMANENT_UPGRADES[prod]
      return {
        product = prod, entity_id = 1, ok = true,
        level = levels[prod] or 0, max_level = spec.MAX_LEVELS,
        cost = spec.PRICE_GOLD_BEANS, currency = GOLD_BEANS,
      }
    end,
    apply_purchase = function(_, _, prod)
      levels[prod] = (levels[prod] or 0) + 1
      return { ok = true, level = levels[prod] }
    end,
    validate_revive = function() return 1 end,
    apply_paid_revive = function(_, _, mode, rid)
      paid_revives = paid_revives + 1
      return { ok = true, account_id = "acc-1", entity_id = 1, mode = mode, request_id = rid }
    end,
    sync_account_context = function(_, _, ctx)
      for k, v in pairs(ctx.permanent_levels or {}) do levels[k] = v end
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
    purchase = purchase, pers = pers, store = store, receipts = receipts, levels = levels,
    get_paid_revives = function() return paid_revives end,
    player = { UserId = "acc-1" }, root_b = root_b, player_b = player_b,
  }
end

describe("server.gate Purchase 纯用例状态机 L3 单测", function()
  it("超时释放槽位、发出超时回执并允许新单，迟到付款仍幂等补入账且重复回调去重", function()
    local h = make_harness()
    local ok, st = h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-to-1", product = UP.SIZE })
    assert.are.same({ true, "pending" }, { ok, st })

    -- 待付款期间同账号第二笔请求必须报 CONFLICT
    local ok_conf, r_conf = h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-conf", product = UP.SPEED })
    assert.are.same({ false, RR.CONFLICT }, { ok_conf, r_conf })

    -- 单步跳时钟超过 15s（show_time 10s + grace 5s），零 NPC 空转
    h.purchase:advance(15.01)
    assert.is_true(#h.receipts >= 1)
    assert.are.equal(RR.PURCHASE_TIMEOUT, h.receipts[#h.receipts].reason)
    assert.are.equal("r-to-1", h.receipts[#h.receipts].request_id)

    -- 槽位已释放，可立刻发起新购买
    local ok_next, st_next = h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-new", product = UP.SPEED })
    assert.are.same({ true, "pending" }, { ok_next, st_next })

    -- 旧单迟到付款仍能幂等补入账至 1 级，重复回调返回 DUPLICATE 且不加两级
    local raw_size = GoodsCatalog.get_raw_id(UP.SIZE)
    assert.is_true(h.purchase:on_purchase_completed("acc-1", raw_size, 1, h.player))
    assert.are.equal(1, h.levels[UP.SIZE])
    local dup_ok, dup_reason = h.purchase:on_purchase_completed("acc-1", raw_size, 1, h.player)
    assert.are.same({ true, RR.DUPLICATE, 1 }, { dup_ok, dup_reason, h.levels[UP.SIZE] })

    h.purchase:dispose()
  end)

  it("预检协程让出交错期间并发请求被拒，换纪元后旧协程恢复不得污染新会话", function()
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

    -- 同一纪元让出期间并发第二笔必须报 CONFLICT
    local ok_mid, reason_mid = h.purchase:request_purchase(h.player, "acc-1", { request_id = "r-mid", product = UP.SPEED })
    assert.are.same({ false, RR.CONFLICT }, { ok_mid, reason_mid })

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
end)
