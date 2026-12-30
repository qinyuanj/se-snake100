local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Host = require("server.gate.api").Host
local UiKit = require("client.arena_panels.api")
local H = require("tests.support.arena_test_helpers")
local FakeUI = require("tests.support.fake_ui_factory")
local HH = require("tests.support.host_test_helpers")
local GoodsCatalog = require("tests.support.server_gate_harness").GoodsCatalog

local Formulas = Kernel.Formulas
local CH, MT = Protocol.CHANNELS, Protocol.MESSAGE_TYPES
local UP, MD, RS = Protocol.UPGRADES, Protocol.REVIVE_MODES, Protocol.REJECTION_REASONS
local raw_id, ACC, STEP_S, SNAP_S, TO_S, WRITES = GoodsCatalog.get_raw_id, "purchase-interleaving", 1 / 30, 0.2, 15.01, 4
local SUP, AMB, PCI, SR = "superseded_purchase", "ambiguous_completion", "post_charge_invalid", "send_receipt"
local eq, same, fields, ok_t = assert.are.equal, assert.are.same, H.assert_fields, assert.is_true

describe("购买交错时序", function()
  local fake, store, com, seq

  local function cleanup()
    if fake == nil then return end
    Host.dispose()
    fake:uninstall()
    fake = nil
  end

  local function reset()
    cleanup()
    math.randomseed(114, 88)
    fake = HH.new_fake_host()
    fake:install()
    store, com, seq = fake:account_store(), fake.commodity_service, 0
    store.data[ACC] = HH.make_account_record(0, 0, nil, 6, 0)
    HH.mount_with_gm()
  end

  before_each(reset)

  after_each(cleanup)

  local function send(p, kind, id, f)
    seq = seq + 1
    f.request_id = id
    HH.send_command_as(fake, p, assert(Protocol.new_message(kind, seq, f)))
  end

  local function enter(p, color)
    send(p, MT.ENTER_ROOM, "enter", {})
    send(p, MT.SELECT_COLOR, "color", { color_index = color or 1 })
    HH.wait_until_revive_waiting(fake, p)
  end

  local function join(id, color)
    local aid = id or ACC
    if id ~= nil then store.data[aid] = HH.make_account_record(0, 0, nil, 6, 0) end
    local p = fake:add_player(fake:make_player(aid))
    enter(p, color)
    return p
  end

  local function wire_buy(serial, id, prod)
    local msg = assert(Protocol.new_message(MT.PURCHASE_REQUEST, serial, { request_id = id, product = prod }))
    return assert(Protocol.encode(msg))
  end

  local function co_op(co, fn, ...)
    local c = co or coroutine.create(fn)
    local ok, err = coroutine.resume(c, ...)
    ok_t(ok, tostring(err))
    local want = "suspended"
    if co ~= nil then want = "dead" end
    eq(want, coroutine.status(c))
    return c
  end

  local function panel_for(p, ch)
    local ui = FakeUI.new()
    local panel = UiKit.RevivePanel.new(ui)
    panel:Init()
    panel:Update(assert(HH.latest_snapshot_any(fake, p)))
    local applied = {}
    if ch ~= nil then
      fake:remote(ch).OnClientEvent:Connect(function(payload)
        applied[#applied + 1] = panel:apply_receipt(assert(Protocol.decode_payload(payload)))
      end)
    end
    return panel, ui.nodes, applied
  end

  local function assert_r(ch, idx, f, who)
    local out = assert(fake:outbound(ch)[idx])
    local r = assert(Protocol.decode_payload(out.payload))
    if who ~= nil then eq(who, out.player) end
    if f ~= nil then fields(r, f) end
    return r
  end

  local function run(p, steps, panel)
    local cmd = fake:remote(CH.COMMAND).OnServerEvent
    for _, s in ipairs(steps) do
      local op = s[1]
      if op == "b" then
        send(s[4] or p, MT.PURCHASE_REQUEST, s[2], { product = s[3] })
      elseif op == "p" then
        for _ = 1, s[3] or 1 do com:complete_purchase(raw_id(s[2]), 1, s[4] or p) end
      elseif op == "a" then
        fake:advance_time(s[2])
      elseif op == "w" then
        HH.wait_until_revive_waiting(fake, s[2] or p)
      elseif op == "t" then
        send(p, MT.PURCHASE_REQUEST, s[2], { product = s[3] })
        fake:advance_time(TO_S)
        HH.wait_until_revive_waiting(fake, p)
      elseif op == "f" then
        for _ = 1, s[3] or 1 do cmd:Fire(s[4] or p, s[2]) end
      elseif op == "v" then
        send(p, MT.CHOOSE_REVIVE, s[2], { mode = s[3] })
      elseif op == "ri" then
        send(p, MT.PURCHASE_REQUEST, s[2], { product = s[3] })
        store.update_failures = WRITES
        com:complete_purchase(raw_id(s[3]), 1, p)
        eq(0, store.update_failures)
      elseif op == "c" then
        if s[2] ~= nil then eq(s[2], #com.prompt_calls) end
        if s[3] ~= nil then eq(s[3], #fake:outbound(CH.SHOP)) end
        local rec = assert(store.data[ACC])
        if s[4] ~= nil then same(s[4], rec.processed_request_order) end
        if s[5] ~= nil then fields(rec.permanent_levels, s[5]) end
      elseif op == "r" then
        assert_r(s[2], s[3], s[4], s[5])
      elseif op == "er" then
        local n = 0
        for _, e in ipairs(Host.get_account_errors().purchase) do
          if e.account_id == ACC and e.stage == s[2] and e.request_id == s[3] then
            eq(s[4], e.error)
            n = n + 1
          end
        end
        eq(1, n, s[3])
      elseif op == "sa" then
        com.goods[raw_id(s[2])].IsForSale = s[3]
      elseif op == "dl" then
        com.goods[raw_id(s[2])] = nil
      elseif op == "pe" then
        com.prompt_error = s[2]
      elseif op == "rm" then
        fake:remove_player(s[2] or p)
      elseif op == "rt" then
        local ok, err = Host.retry_pending_purchase(ACC)
        eq(s[2], ok)
        if s[3] ~= nil then eq(s[3], err) end
      elseif op == "lp" then
        fields(HH.latest_snapshot_any(fake, s[3] or p).local_player, s[2])
      elseif op == "bp" then
        ok_t(panel:begin_purchase(s[2], s[3]))
      elseif op == "br" then
        ok_t(panel:begin_revive(s[2], s[3]))
      end
    end
  end

  local function stage_A_B(p)
    seq = seq + 1
    local first = wire_buy(seq, "A", UP.SIZE)
    seq = seq + 1
    local paid = wire_buy(seq, "B", UP.SIZE)
    run(p, {
      { "f", first }, { "c", 1 }, { "a", TO_S },
      { "r", CH.SHOP, 1, { request_id = "A", reason = RS.PURCHASE_TIMEOUT } },
      { "w" }, { "f", paid }, { "er", SUP, "A", AMB }, { "p", UP.SIZE },
    })
    return first, paid
  end

  local upgrades = { UP.SNAKE_BODY, UP.SIZE, UP.SPEED, UP.MAGNET, UP.REVIVE_TIME_CARD }

  local function enter_color()
    local player = fake:add_player(fake:make_player(ACC))
    send(player, MT.ENTER_ROOM, "enter", {})
    HH.advance_snapshots(fake)
    return player
  end

  it("选色并行预购五项，到账后商城、首次出生与首次阵亡读取同一账号等级", function()
    local player = enter_color()
    for _, product in ipairs(upgrades) do
      send(player, MT.PURCHASE_REQUEST, "buy-" .. product, { product = product })
    end
    eq(5, #com.prompt_calls)
    for _, product in ipairs(upgrades) do com:complete_purchase(raw_id(product), 1, player) end
    HH.advance_snapshots(fake)
    local before = assert(HH.latest_snapshot_any(fake, player).local_player, "选色快照缺少商城")
    fields(before, { account_id = ACC, entity_id = H.NIL, revive = H.NIL })
    for _, product in ipairs(upgrades) do
      eq(1, before.shop[product].level)
      eq(1, store.data[ACC].permanent_levels[product])
      eq(1, store.data[ACC].processed_requests["buy-" .. product].level)
    end
    send(player, MT.SELECT_COLOR, "color", { color_index = 10 })
    fake:advance_time(STEP_S)
    local snake = assert(H.find_snake(HH.latest_snapshot_any(fake, player), ACC))
    fields(snake, { color_index = 10, score = 20 })
    fields(snake.attributes, { speed_tier = 1, size_tier = 1, magnet_tier = 1 })
    HH.wait_until_revive_waiting(fake, player)
    eq(90, HH.latest_snapshot_any(fake, player).local_player.revive.total_ticks)
  end)

  it("选色超时后入场再付：不追改活蛇和已开始的等待，下一次出生和阵亡各生效一次", function()
    local player = enter_color()
    run(player, {
      { "b", "body", UP.SNAKE_BODY }, { "a", 14.99 }, { "c", 1, 0 },
      { "b", "repeat", UP.SNAKE_BODY }, { "c", 1, 1 },
      { "r", CH.SHOP, 1, { request_id = "repeat", reason = RS.CONFLICT } },
      { "a", 0.02 }, { "r", CH.SHOP, 2, { request_id = "body", reason = RS.PURCHASE_TIMEOUT } },
      { "b", "card", UP.REVIVE_TIME_CARD },
    })
    send(player, MT.SELECT_COLOR, "color", { color_index = 2 })
    run(player, { { "a", STEP_S }, { "p", UP.SNAKE_BODY, 2 }, { "a", SNAP_S } })
    eq(10, H.find_snake(HH.latest_snapshot_any(fake, player), ACC).score)
    run(player, {
      { "w" }, { "p", UP.REVIVE_TIME_CARD, 2 }, { "a", SNAP_S },
      { "c", 2, 4, { "body", "card" }, { SNAKE_BODY = 1, REVIVE_TIME_CARD = 1 } },
    })
    eq(240, HH.latest_snapshot_any(fake, player).local_player.revive.total_ticks)
    run(player, { { "v", "coin", MD.PARADISE_COIN }, { "p", MD.PARADISE_COIN }, { "a", SNAP_S } })
    eq(20, H.find_snake(HH.latest_snapshot_any(fake, player), ACC).score)
    HH.wait_until_revive_waiting(fake, player)
    eq(150, HH.latest_snapshot_any(fake, player).local_player.revive.total_ticks)
  end)

  it("选色满级直发不拉单，未满级超时可重开且重放完成仅升一级", function()
    store.data[ACC].permanent_levels.SIZE = 30
    local player = enter_color()
    run(player, {
      { "b", "max", UP.SIZE }, { "c", 0, 1 },
      { "r", CH.SHOP, 1, { request_id = "max", reason = RS.MAX_LEVEL, level = 30 } },
      { "b", "first", UP.SPEED }, { "a", TO_S }, { "c", 1, 2 },
      { "r", CH.SHOP, 2, { request_id = "first", reason = RS.PURCHASE_TIMEOUT } },
      { "b", "second", UP.SPEED }, { "c", 2, 2 }, { "p", UP.SPEED, 2 },
      { "c", 2, 3, { "second" }, { SIZE = 30, SPEED = 1 } },
      { "r", CH.SHOP, 3, { request_id = "second", ok = true, level = 1 } },
    })
  end)

  for _, product in ipairs(upgrades) do
    it(product .. " 仅选色和复活等待可开窗，战斗直发拒绝", function()
      local player = enter_color()
      run(player, {
        { "b", "before", product }, { "c", 1 }, { "p", product },
        { "r", CH.SHOP, 1, { ok = true, level = 1, product = product } },
      })
      send(player, MT.SELECT_COLOR, "color", { color_index = 3 })
      HH.advance_snapshots(fake)
      run(player, {
        { "b", "alive", product }, { "c", 1 },
        { "r", CH.SHOP, 2, { request_id = "alive", reason = RS.INVALID_STATE } },
        { "w" }, { "b", "dead", product }, { "c", 2 },
      })
    end)
  end

  for _, mode in ipairs({ MD.PARADISE_COIN, MD.KEEP_REVIVE }) do
    it(mode .. " 选色与战斗直发均拒绝，仅复活等待可开窗", function()
      local player = enter_color()
      run(player, {
        { "v", "before", mode }, { "c", 0 },
        { "r", CH.REVIVE, 1, { request_id = "before", reason = RS.INVALID_STATE } },
      })
      send(player, MT.SELECT_COLOR, "color", { color_index = 3 })
      HH.advance_snapshots(fake)
      run(player, {
        { "v", "alive", mode }, { "c", 0 },
        { "r", CH.REVIVE, 2, { request_id = "alive", reason = RS.INVALID_STATE } },
        { "w" }, { "v", "dead", mode }, { "c", 1 },
      })
    end)
  end

  it("已裁超时重放、停售 ID 换商品及大量停售预检失败后追踪去重均不重开", function()
    local p = join()
    local orig, paid = stage_A_B(p)
    run(p, {
      { "c", 2, 2, { "B" }, { SIZE = 1 } }, { "f", orig, 2 }, { "p", UP.SIZE },
      { "c", 2, 2, { "B" }, { SIZE = 1 } }, { "rm" },
    })
    p = join()
    local other = join("other-buyer", 2)
    run(p, {
      { "f", orig }, { "c", 2 }, { "f", orig, 1, other }, { "w" }, { "b", "C", UP.SIZE },
      { "f", orig }, { "c", 4, 2 }, { "p", UP.SIZE }, { "c", nil, nil, { "B", "C" }, { SIZE = 2 } },
    })
    eq(other, com.prompt_calls[3].player)

    local limit = Protocol.LIMITS.MAX_TRACKED_REQUESTS
    run(p, {
      { "p", UP.SIZE, 1, other }, { "w" }, { "t", "late", UP.MAGNET },
      { "pe", "not_for_sale" }, { "b", "prompt-failed", UP.SPEED }, { "pe", nil },
      { "r", CH.SHOP, 6, { request_id = "prompt-failed", ok = false } }, { "c", 6 }, { "sa", UP.SPEED, false },
    })
    for i = 1, limit do send(p, MT.PURCHASE_REQUEST, "unlisted-" .. i, { product = UP.SPEED }) end
    local rc = limit + 6
    run(p, {
      { "sa", UP.SPEED, true }, { "c", 6, rc },
      { "r", CH.SHOP, rc, { request_id = "unlisted-" .. limit, reason = RS.NOT_FOR_SALE } },
      { "f", orig, 1, other }, { "p", UP.SIZE, 1, other }, { "f", paid }, { "p", UP.SIZE }, { "p", UP.MAGNET, 2 },
      { "f", orig }, { "p", UP.SIZE }, { "c", 6, nil, { "B", "C", "late" }, { SIZE = 2, MAGNET = 1 } },
      { "b", "prompt-failed", UP.MAGNET }, { "p", UP.MAGNET },
      { "c", 6, rc + 1, { "B", "C", "late" }, { MAGNET = 1 } },
    })
    local ob = store.data["other-buyer"]
    same({ { "A" }, 1 }, { ob.processed_request_order, ob.permanent_levels.SIZE })

    reset()
    run(join(), {
      { "sa", UP.SPEED, false }, { "b", "catalog", UP.SPEED },
      { "r", CH.SHOP, 1, { request_id = "catalog", reason = RS.NOT_FOR_SALE, ok = false } },
      { "sa", UP.SPEED, true }, { "b", "catalog", UP.SPEED }, { "b", "catalog", UP.MAGNET },
      { "c", 0, 1 }, { "b", "new-id", UP.MAGNET }, { "p", UP.MAGNET },
      { "c", nil, nil, { "new-id" }, { MAGNET = 1 } },
    })
  end)

  it("预检无回执恢复原样重试（档案已/未加载），及跨重进旧新 Player 归属与入账", function()
    for _, loaded in ipairs({ false, true }) do
      reset()
      local exp = "loaded"
      if not loaded then store.get_failures, exp = 20, "load_failed" end
      local p, orig = fake:add_player(fake:make_player(ACC)), wire_buy(3, "same-id", UP.SIZE)
      eq(exp, Host.get_account_status(ACC))
      run(p, { { "f", orig }, { "c", 0, 0 } })
      if not loaded then
        store.get_failures = 0
        ok_t(Host.load_account(p))
      end
      enter(p, 1)
      run(p, { { "f", orig }, { "c", 1 }, { "p", UP.SIZE }, { "c", nil, 1, { "same-id" }, { SIZE = 1 } } })
    end

    reset()
    local old0 = join()
    run(old0, { { "b", "old", UP.SIZE }, { "p", UP.SIZE }, { "rm" } })
    local cur0 = join()
    run(cur0, {
      { "b", "new", UP.SIZE }, { "p", UP.SIZE, 1, old0 }, { "c", nil, 1, { "old" }, { SIZE = 1 } },
      { "p", UP.SIZE, 2 }, { "r", CH.SHOP, 2, { request_id = "new" }, cur0 },
      { "c", nil, 2, { "old", "new" }, { SIZE = 2 } },
    })

    for _, old_first in ipairs({ true, false }) do
      reset()
      local old = join()
      run(old, { { "b", "old", UP.SIZE }, { "a", TO_S }, { "rm" } })
      local cur = join()
      local p1, p2, id1, id2 = old, cur, "old", "new"
      if not old_first then p1, p2, id1, id2 = p2, p1, id2, id1 end
      run(cur, {
        { "b", "new", UP.SIZE }, { "p", UP.SIZE, 2, p1 }, { "c", nil, nil, { id1 }, { SIZE = 1 } },
        { "p", UP.SIZE, 2, p2 }, { "c", nil, 3, { id1, id2 }, { SIZE = 2 } },
        { "r", CH.SHOP, 2, { ok = true, request_id = id1 }, cur },
        { "r", CH.SHOP, 3, { ok = true, request_id = id2 }, cur },
      })
    end
  end)

  it("裁剪超时旧单复核、重试预留跨商品 ID、同键冲突复核与离场重试 GC 回收", function()
    local p = join()
    run(p, { { "t", "first", UP.SIZE } })
    com.on_prompt = function() coroutine.yield() end
    local s2 = co_op(nil, send, p, MT.PURCHASE_REQUEST, "second", { product = UP.SIZE })
    run(p, { { "a", TO_S }, { "w" } })
    local s3 = co_op(nil, send, p, MT.PURCHASE_REQUEST, "third", { product = UP.SIZE })
    co_op(s3)
    co_op(s2)
    run(p, {
      { "p", UP.SIZE, 2 }, { "c", nil, nil, { "third" }, { SIZE = 1 } },
      { "er", SUP, "first", AMB }, { "er", SUP, "second", AMB },
    })

    reset()
    run(join(), {
      { "ri", "retry-key", UP.SIZE }, { "p", UP.SIZE }, { "b", "next-size", UP.SIZE }, { "p", UP.SIZE },
      { "b", "retry-key", UP.SPEED }, { "c", 2 }, { "rt", true },
      { "c", nil, nil, { "next-size", "retry-key" }, { SIZE = 2, SPEED = 0 } },
      { "rt", false, "no_pending_purchase" },
    })
    eq(UP.SIZE, store.data[ACC].processed_requests["retry-key"].product)

    reset()
    local p3 = join()
    run(p3, { { "ri", "collision", UP.SIZE } })
    local r3, eid3 = store.data[ACC], HH.latest_snapshot_any(fake, p3).local_player.entity_id
    r3.permanent_levels.SPEED, r3.processed_request_order = 1, { "collision" }
    r3.processed_requests = {
      collision = {
        account_id = ACC, request_id = "collision", entity_id = eid3, product = UP.SPEED,
        level = 1, max_level = 30, ok = true, cost = 5, currency = Protocol.CURRENCIES.GOLD_BEANS, balance = 0,
      },
    }
    run(p3, {
      { "rt", false, RS.CONFLICT }, { "c", nil, nil, { "collision" }, { SIZE = 0 } },
      { "er", "persist_rejected", "collision", "request_id_collision" },
      { "r", CH.SHOP, 1, { ok = false, product = UP.SIZE, reason = RS.CONFLICT } },
    })
    eq(UP.SPEED, r3.processed_requests.collision.product)

    reset()

    local weak
    do
      local p4, shop = join(), fake:remote(CH.SHOP)
      run(p4, { { "ri", "size-retry", UP.SIZE }, { "ri", "speed-retry", UP.SPEED } })
      local tx = shop.FireClient
      shop.FireClient = function() error("回执发送失败", 0) end
      run(p4, {
        { "b", "paid-magnet", UP.MAGNET }, { "p", UP.MAGNET },
        { "er", SR, "paid-magnet", "回执发送失败" }, { "rm" },
      })
      weak = setmetatable({ p4 }, { __mode = "v" })
      shop.FireClient = tx
    end
    for _, msgs in pairs(fake.sent) do
      for i = #msgs, 1, -1 do msgs[i] = nil end
    end
    for i = #com.prompt_calls, 1, -1 do com.prompt_calls[i] = nil end
    collectgarbage("collect")
    assert.is_nil(weak[1], "待补写订单不能持有离场 Player")
    ok_t(Host.retry_pending_purchase(ACC))

    local cur = join()
    run(cur, {
      { "rt", true }, { "c", nil, 1, { "paid-magnet", "size-retry", "speed-retry" }, { SIZE = 1, SPEED = 1 } },
      { "r", CH.SHOP, 1, { ok = true, request_id = "speed-retry" }, cur },
    })
  end)

  it("离场后旧预检、旧开窗抛错与旧停售发送恢复均不干扰重进会话", function()
    for _, c in ipairs({
      { old_id = "retry", new_id = "retry", p0 = 0, p1 = 1, k = "pre" },
      { old_id = "old-prompt", new_id = "new-prompt", p0 = 1, p1 = 2, k = "prm" },
      { old_id = "unsent", new_id = "unsent", p0 = 0, p1 = 1, k = "snd" },
    }) do
      reset()
      local old, cmd, shop = join(), fake:remote(CH.COMMAND).OnServerEvent, fake:remote(CH.SHOP)
      local w, orig_info, orig_tx = wire_buy(3, c.old_id, UP.SIZE), com.GetGoodsInfo, shop.FireClient
      if c.k == "pre" then
        com.GetGoodsInfo = function(s, rid)
          coroutine.yield()
          return orig_info(s, rid)
        end
      elseif c.k == "prm" then
        com.on_prompt = function(p)
          if p == old then
            coroutine.yield()
            error("旧玩家开窗失败", 0)
          end
        end
      else
        com.goods[raw_id(UP.SIZE)].IsForSale = false
        shop.FireClient = function(s, recp, payload)
          if recp == old then
            coroutine.yield()
            return orig_tx(s, recp, payload)
          end
          error("新玩家回执首发失败", 0)
        end
      end
      local co = co_op(nil, cmd.Fire, cmd, old, w)
      if c.k == "snd" then cmd:Fire(old, w) end
      run(old, { { "c", c.p0, 0 }, { "rm" }, { "sa", UP.SIZE, true } })
      if c.k == "pre" then com.GetGoodsInfo = orig_info end

      local cur = join()
      local panel = panel_for(cur)
      if c.k == "prm" then run(cur, { { "f", w }, { "c", 1 } }) end
      ok_t(panel:begin_purchase(UP.SIZE, c.new_id))
      if c.k == "prm" then
        run(cur, { { "b", c.new_id, UP.SIZE } })
      else
        cmd:Fire(cur, w)
      end
      same({ c.p1, cur }, { #com.prompt_calls, com.prompt_calls[c.p1].player })
      local idx = 1
      if c.k == "snd" then
        idx = 2
        run(cur, {
          { "p", UP.SIZE }, { "c", nil, 0, { c.new_id }, { SIZE = 1 } },
          { "er", SR, c.new_id, "新玩家回执首发失败" },
        })
        ok_t(panel:view().shop_by_id[UP.SIZE].pending)
        shop.FireClient = orig_tx
        co_op(co)
        fake:advance_time(1.05)
        run(cur, {
          { "c", nil, 2 },
          { "r", CH.SHOP, 1, { request_id = c.old_id, ok = false, reason = RS.NOT_FOR_SALE }, old },
        })
      else
        co_op(co)
        same({ 0, true }, { #fake:outbound(CH.SHOP), panel:view().shop_by_id[UP.SIZE].pending })
        run(cur, { { "p", UP.SIZE }, { "f", w } })
        if c.k == "pre" then run(cur, { { "p", UP.SIZE } }) end
        run(cur, { { "a", TO_S }, { "c", c.p1, 1, { c.new_id }, { SIZE = 1 } } })
      end

      local r = assert_r(CH.SHOP, idx, { request_id = c.new_id, product = UP.SIZE, ok = true, level = 1 }, cur)
      ok_t(panel:apply_receipt(r))
      same({ false, "购买成功" }, { panel:view().shop_by_id[UP.SIZE].pending, panel:view().feedback_text })
    end
  end)

  it("面板回执与反馈交错：旧世代复活补发、超时后终态替换、旧失败保留新反馈与满级减时卡自动复活", function()
    local p, rev = join(), fake:remote(CH.REVIVE)
    local panel, _, applied = panel_for(p, CH.REVIVE)
    local tx, n = rev.FireClient, 0
    rev.FireClient = function(s, recp, payload)
      if assert(Protocol.decode_payload(payload)).request_id == "old-revive" then
        n = n + 1
        if n < 2 then error("延后复活回执") end
      end
      tx(s, recp, payload)
    end
    run(p, {
      { "br", MD.KEEP_REVIVE, "old-revive" }, { "v", "old-revive", MD.KEEP_REVIVE },
      { "p", MD.KEEP_REVIVE }, { "a", SNAP_S }, { "lp", { revive = H.NIL } },
    }, panel)

    local live = assert(HH.latest_snapshot_any(fake, p))
    panel:Update(live)
    run(p, { { "w" } })
    local nw = assert(HH.latest_snapshot_any(fake, p))
    eq(live.local_player.entity_id, nw.local_player.entity_id)
    panel:Update(nw)
    local rem = nw.local_player.revive.remaining_ticks
    ok_t(rem > 0)
    -- 上一轮待确认复活未收到回执前跨轮保留，按钮保持待确认且不可发起新一轮复活。
    same({ false, true, true }, {
      panel:begin_revive(MD.PARADISE_COIN, "new-revive"),
      panel:view().modes_by_id[MD.PARADISE_COIN].pending, panel:view().visible,
    })
    eq("已拉起支付面板，未付款稍候自动恢复，不影响购买其他商品", panel:view().feedback_text)
    fake:advance_time(1.05)
    -- 旧世代回执到达后仅清除旧待确认，不隐藏已开始的下一轮等待与倒计时。
    same({ { true }, true, false }, {
      applied, panel:view().visible, panel:view().modes_by_id[MD.PARADISE_COIN].pending,
    })
    fields(panel:view(), { visible = true, remaining_ticks = rem })
    local began = panel:begin_revive(MD.PARADISE_COIN, "new-revive")
    if began then send(p, MT.CHOOSE_REVIVE, "new-revive", { mode = MD.PARADISE_COIN }) end
    same({ true, true }, { began, panel:view().modes_by_id[MD.PARADISE_COIN].pending })

    reset()
    local p2 = join()
    local pn2, nd2, ap2 = panel_for(p2, CH.REVIVE)
    run(p2, { { "br", MD.KEEP_REVIVE, "unlisted" }, { "v", "unlisted", MD.KEEP_REVIVE }, { "a", TO_S } }, pn2)
    eq("复活失败: 付款已超时", nd2.revive_feedback_text.Text)
    run(p2, { { "sa", MD.KEEP_REVIVE, false }, { "p", MD.KEEP_REVIVE }, { "er", PCI, "unlisted", RS.NOT_FOR_SALE } })
    same({ { true, true }, "复活失败: 商品未在售", true }, {
      ap2, nd2.revive_feedback_text.Text, nd2.revive_mode_keep_revive_button.TouchEnabled,
    })
    assert.is_false(pn2:apply_receipt(assert_r(CH.REVIVE, 2)))

    reset()
    local p3 = join()
    local pn3, nd3, ap3 = panel_for(p3, CH.SHOP)
    ok_t(nd3.revive_open_shop_button:simulate_click())
    run(p3, {
      { "bp", UP.SIZE, "old-size" }, { "t", "old-size", UP.SIZE }, { "sa", UP.SPEED, false },
      { "bp", UP.SPEED, "new-speed" }, { "b", "new-speed", UP.SPEED }, { "dl", UP.SIZE }, { "p", UP.SIZE },
    }, pn3)
    local r3 = assert_r(CH.SHOP, 3, { reason = RS.NOT_FOUND })
    same({ { true, true, true }, "购买失败: 商品未在售", true }, {
      ap3, nd3.revive_feedback_text.Text, nd3.revive_shop_SIZE_button.TouchEnabled,
    })
    assert.is_false(pn3:apply_receipt(r3))

    reset()
    local prod, k = UP.REVIVE_TIME_CARD, "revive_shop_REVIVE_TIME_CARD_"
    store.data[ACC].permanent_levels[prod] = 98
    local p4 = join()
    local pn4, nd4, ap4 = panel_for(p4, CH.SHOP)
    ok_t(nd4.revive_open_shop_button:simulate_click())
    ok_t(HH.latest_snapshot_any(fake, p4).local_player.revive.remaining_ticks > 0)
    run(p4, { { "bp", prod, "last-card" }, { "b", "last-card", prod } }, pn4)
    assert.is_nil(nd4.revive_mode_free_button)
    run(p4, { { "p", prod }, { "r", CH.SHOP, 1, { ok = true, level = 99 } } })
    same({ { true }, "99/99", false, true }, {
      ap4, nd4[k .. "level"].Text, nd4[k .. "button"].TouchEnabled, pn4:view().visible,
    })
    run(p4, { { "a", 1.05 }, { "lp", { revive = H.NIL } } })
    pn4:Update(assert(HH.latest_snapshot_any(fake, p4)))
    same({ false, false }, { pn4:view().visible, nd4.revive_countdown_value.Visible })
  end)

  it("五项强化和复活组同时待付，首单满 15 秒只释放自身，跨复活补单仅发一次", function()
    local player = join()
    local panel = panel_for(player, CH.SHOP)
    local products = { UP.SIZE, UP.SPEED, UP.MAGNET, UP.REVIVE_TIME_CARD, UP.SNAKE_BODY }
    for index, product in ipairs(products) do
      local request = "all-" .. product
      run(player, { { "bp", product, request }, { "b", request, product } }, panel)
      if index == 1 then fake:advance_time(1) end
    end
    run(player, {
      { "br", MD.KEEP_REVIVE, "keep" }, { "v", "keep", MD.KEEP_REVIVE },
      { "v", "coin", MD.PARADISE_COIN }, { "r", CH.REVIVE, 1, { request_id = "coin", reason = RS.CONFLICT } },
      { "c", 6, 0 },
    }, panel)
    assert.is_false(panel:begin_revive(MD.PARADISE_COIN, "coin-retry"))
    for _, product in ipairs(products) do
      assert.is_false(panel:begin_purchase(product, "repeat-" .. product))
      ok_t(panel:view().shop_by_id[product].pending)
    end
    run(player, {
      { "a", 13.99 }, { "c", 6, 0 }, { "lp", { session_revive_count = 1 } },
      { "a", 0.02 }, { "c", 6, 1 },
      { "r", CH.SHOP, 1, { request_id = "all-SIZE", reason = RS.PURCHASE_TIMEOUT } },
    })
    panel:Update(HH.latest_snapshot_any(fake, player))
    for _, product in ipairs(products) do
      eq(product ~= UP.SIZE, panel:view().shop_by_id[product].pending, product)
    end
    run(player, {
      { "p", UP.SIZE, 2 }, { "r", CH.SHOP, 2, { request_id = "all-SIZE", ok = true, level = 1 } },
      { "c", 6, 2, { "all-SIZE" }, { SIZE = 1 } },
    })
  end)

  it("单品与复活组独立槽位：跨商品立即开窗、双复活互锁、各自超时释放并按 goodsId 路由迟到完成", function()
    local p = join()
    run(p, {
      { "b", "size-a", UP.SIZE }, { "c", 1, 0 },
      { "b", "size-dup", UP.SIZE },
      { "r", CH.SHOP, 1, { request_id = "size-dup", product = UP.SIZE, reason = RS.CONFLICT } },
      { "b", "speed-a", UP.SPEED }, { "v", "keep-a", MD.KEEP_REVIVE }, { "b", "magnet-a", UP.MAGNET },
      { "v", "coin-a", MD.PARADISE_COIN }, { "c", 4 },
      { "r", CH.REVIVE, 1, { request_id = "coin-a", mode = MD.PARADISE_COIN, reason = RS.CONFLICT } },
      { "p", UP.SIZE }, { "p", UP.SPEED }, { "p", UP.MAGNET },
      { "r", CH.SHOP, 2, { request_id = "size-a", product = UP.SIZE, ok = true, level = 1 } },
      { "r", CH.SHOP, 3, { request_id = "speed-a", product = UP.SPEED, ok = true, level = 1 } },
      { "r", CH.SHOP, 4, { request_id = "magnet-a", product = UP.MAGNET, ok = true, level = 1 } },
      { "c", nil, 4 },
      { "p", MD.KEEP_REVIVE },
      { "r", CH.REVIVE, 2, { request_id = "keep-a", mode = MD.KEEP_REVIVE, ok = true } },
      { "c", nil, nil, { "size-a", "speed-a", "magnet-a" }, { SIZE = 1, SPEED = 1, MAGNET = 1 } },
    })

    -- 新一轮复活等待中并行开三个槽位（两款升级 + 一张付费复活），15s 后各自独立超时释放
    run(p, { { "w" } })
    run(p, {
      { "b", "timeout-size", UP.SIZE }, { "b", "timeout-speed", UP.SPEED },
      { "v", "timeout-keep", MD.KEEP_REVIVE }, { "c", 7 },
      { "a", TO_S }, { "w" },
    })
    local function receipts_for(ch, rid)
      local out = {}
      for _, r in ipairs(HH.collect_channel(fake, ch)) do
        if r.request_id == rid then out[#out + 1] = r end
      end
      return out
    end
    local ts, tsp = receipts_for(CH.SHOP, "timeout-size"), receipts_for(CH.SHOP, "timeout-speed")
    local tk = receipts_for(CH.REVIVE, "timeout-keep")
    fields(ts[1], { ok = false, reason = RS.PURCHASE_TIMEOUT, product = UP.SIZE })
    fields(tsp[1], { ok = false, reason = RS.PURCHASE_TIMEOUT, product = UP.SPEED })
    fields(tk[1], { ok = false, reason = RS.PURCHASE_TIMEOUT, mode = MD.KEEP_REVIVE })

    -- 槽位释放后：未重开同商品时迟到完成按 goodsId 回到原商品槽位；新单可立即再开，复活组可切换另一方式
    run(p, {
      { "p", UP.SIZE }, { "p", UP.SPEED },
      { "c", nil, nil, { "size-a", "speed-a", "magnet-a", "timeout-size", "timeout-speed" },
        { SIZE = 2, SPEED = 2, MAGNET = 1 } },
      { "b", "size-after", UP.SIZE }, { "v", "coin-after", MD.PARADISE_COIN }, { "c", 9 },
      { "p", UP.SIZE }, { "p", MD.PARADISE_COIN },
      { "c", nil, nil, { "size-a", "speed-a", "magnet-a", "timeout-size", "timeout-speed", "size-after" },
        { SIZE = 3, SPEED = 2, MAGNET = 1 } },
    })
    local ts_late, tsp_late = receipts_for(CH.SHOP, "timeout-size"), receipts_for(CH.SHOP, "timeout-speed")
    fields(ts_late[2], { ok = true, product = UP.SIZE, level = 2 })
    fields(tsp_late[2], { ok = true, product = UP.SPEED, level = 2 })
    fields(receipts_for(CH.SHOP, "size-after")[1], { ok = true, product = UP.SIZE, level = 3 })
    local ca = receipts_for(CH.REVIVE, "coin-after")
    fields(ca[1], { ok = true, mode = MD.PARADISE_COIN })
    local lp = HH.latest_snapshot_any(fake, p).local_player
    fields(lp, { session_revive_count = 2 })
  end)

  it("前序落盘让出跨窗口互斥与先付款保护，及同次阵亡与跨世代付费复活边界", function()
    for _, c in ipairs({ { conflict = true, shop_n = 4, idx1 = 3 }, { conflict = false, shop_n = 3, idx1 = 2 } }) do
      reset()
      local p, orig, done = join(), store.UpdateAsync, false
      run(p, { { "t", "late-1", UP.SIZE }, { "c", 1, 1 } })
      store.UpdateAsync = function(s, k, tf)
        if not done then
          done = true
          coroutine.yield()
        end
        return orig(s, k, tf)
      end
      local late_pay = co_op(nil, com.complete_purchase, com, raw_id(UP.SIZE), 1, p)
      if c.conflict then
        run(p, {
          { "r", CH.SHOP, 1, { request_id = "late-1", reason = RS.PURCHASE_TIMEOUT } },
          { "b", "active-2", UP.SPEED }, { "c", 2 }, { "p", UP.SPEED }, { "a", TO_S }, { "c", nil, 1 },
          { "b", "third-3", UP.SPEED }, { "c", 2 },
          { "r", CH.SHOP, 2, { request_id = "third-3", ok = false, reason = RS.CONFLICT } },
        })
      else
        com.on_prompt = function()
          coroutine.yield()
          error("面板返回异常", 0)
        end
        local pr = co_op(nil, send, p, MT.PURCHASE_REQUEST, "active-2", { product = UP.SPEED })
        run(p, { { "p", UP.SPEED } })
        co_op(pr)
        run(p, { { "c", nil, 1 } })
      end
      co_op(late_pay)
      run(p, {
        { "c", nil, c.shop_n, { "late-1", "active-2" }, { SIZE = 1, SPEED = 1 } },
        { "r", CH.SHOP, c.idx1, { request_id = "late-1", ok = true, level = 1 } },
        { "r", CH.SHOP, c.idx1 + 1, { request_id = "active-2", ok = true, level = 1 } },
      })
    end

    reset()
    local p1 = join()
    local lp0 = HH.latest_snapshot_any(fake, p1).local_player
    same({ true, 0 }, { lp0.revive ~= nil, lp0.session_revive_count })
    run(p1, { { "v", "same-death-keep", MD.KEEP_REVIVE }, { "c", 1 }, { "p", MD.KEEP_REVIVE } })
    eq(1, #fake:outbound(CH.REVIVE))

    local r = assert_r(CH.REVIVE, 1, { request_id = "same-death-keep", ok = true, mode = MD.KEEP_REVIVE }, p1)
    same({ true, {} }, { lp0.entity_id ~= r.entity_id, Host.get_account_errors().purchase })
    run(p1, { { "a", SNAP_S }, { "lp", { revive = H.NIL, entity_id = r.entity_id, session_revive_count = 1 } } })

    reset()
    store.data[ACC].permanent_levels[UP.REVIVE_TIME_CARD] = 1
    local p2 = join()
    local lp1 = HH.latest_snapshot_any(fake, p2).local_player
    local eid1, tot1 = lp1.entity_id, assert(lp1.revive).total_ticks
    run(p2, { { "v", "stale-death-keep", MD.KEEP_REVIVE }, { "c", 1 } })
    fake:advance_time(lp1.revive.remaining_ticks * STEP_S + SNAP_S)

    local live = HH.latest_snapshot_any(fake, p2).local_player
    local eid2 = live.entity_id
    fields(live, { revive = H.NIL, session_revive_count = 1 })
    assert.are_not.equal(eid1, eid2)
    run(p2, { { "w" }, { "lp", { entity_id = eid2, session_revive_count = 1 } } })
    local lp2 = assert(HH.latest_snapshot_any(fake, p2)).local_player
    local tot2 = assert(lp2.revive).total_ticks
    ok_t(tot2 > tot1 and lp2.revive.remaining_ticks > 0)
    run(p2, {
      { "p", MD.KEEP_REVIVE }, { "er", PCI, "stale-death-keep", RS.INVALID_STATE },
      { "r", CH.REVIVE, 1, { request_id = "stale-death-keep", ok = false, reason = RS.INVALID_STATE } },
      { "a", SNAP_S }, { "lp", { entity_id = eid2, session_revive_count = 1 } },
    })

    local rv3 = assert(HH.latest_snapshot_any(fake, p2).local_player.revive)
    same({ 1, tot2, true }, { #fake:outbound(CH.REVIVE), rv3.total_ticks, rv3.remaining_ticks > 0 })
    run(p2, { { "v", "second-death-paradise", MD.PARADISE_COIN }, { "c", 2 }, { "p", MD.PARADISE_COIN } })

    local r2 = assert_r(CH.REVIVE, 2, { request_id = "second-death-paradise", ok = true })
    same({ 2, true }, { #fake:outbound(CH.REVIVE), eid2 ~= r2.entity_id })
    run(p2, { { "a", SNAP_S }, { "lp", { revive = H.NIL, entity_id = r2.entity_id, session_revive_count = 2 } } })
  end)

  it("减时卡跨复活状态入账：同次等待即时减时、自动复活、他法复活与超时补单均永久加级，满级转复核", function()
    -- 仍处于同一次 ReviveWaiting 时到账：立即永久 +1 并实时重算扣减当前剩余等待
    local p0 = join()
    local wait0 = assert(HH.latest_snapshot_any(fake, p0).local_player.revive)
    eq(Formulas.reviveWaitTicks(0, 0), wait0.total_ticks)
    run(p0, { { "b", "card-same-wait", UP.REVIVE_TIME_CARD }, { "p", UP.REVIVE_TIME_CARD } })
    local same_rcpt = assert_r(CH.SHOP, 1, {
      request_id = "card-same-wait", product = UP.REVIVE_TIME_CARD, ok = true, level = 1, max_level = 99,
    })
    local reduced = Formulas.reviveWaitTicks(0, 0) - Formulas.reviveWaitTicks(0, 1)
    eq(wait0.remaining_ticks - reduced, same_rcpt.revive_remaining_ticks)
    same({ 1, {} }, { store.data[ACC].permanent_levels.REVIVE_TIME_CARD, Host.get_account_errors().purchase })
    run(p0, { { "a", SNAP_S } })
    local wait1 = assert(HH.latest_snapshot_any(fake, p0).local_player.revive)
    eq(Formulas.reviveWaitTicks(0, 1), wait1.total_ticks)
    ok_t(wait1.remaining_ticks > 0 and wait1.remaining_ticks < wait0.remaining_ticks)

    -- 15s 内到账：倒计时归零自动免费复活后仍永久 +1，重复通知不重复加级
    reset()
    local p = join()
    local w0 = assert(HH.latest_snapshot_any(fake, p).local_player.revive)
    eq(Formulas.reviveWaitTicks(0, 0), w0.total_ticks)
    run(p, {
      { "b", "card-after-free", UP.REVIVE_TIME_CARD },
      { "a", w0.remaining_ticks * STEP_S + SNAP_S },
      { "lp", { revive = H.NIL, session_revive_count = 1 } },
      { "p", UP.REVIVE_TIME_CARD, 2 },
      { "a", SNAP_S },
      { "lp", { upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 1 } } },
    })
    local free_rcpt = assert_r(CH.SHOP, 1, {
      request_id = "card-after-free", product = UP.REVIVE_TIME_CARD, ok = true, level = 1, max_level = 99,
    })
    assert.is_nil(free_rcpt.revive_remaining_ticks)
    same({ 1, 1, {} }, {
      store.data[ACC].permanent_levels.REVIVE_TIME_CARD, #HH.collect_channel(fake, CH.SHOP),
      Host.get_account_errors().purchase,
    })
    run(p, { { "w" }, { "a", SNAP_S } })
    eq(Formulas.reviveWaitTicks(1, 1), assert(HH.latest_snapshot_any(fake, p).local_player.revive).total_ticks)

    -- 15s 内到账：通过 KeepRevive 复活后仍永久 +1，不触发二次复活
    reset()
    local p2 = join()
    run(p2, {
      { "b", "card-after-keep", UP.REVIVE_TIME_CARD },
      { "v", "keep-now", MD.KEEP_REVIVE },
      { "p", MD.KEEP_REVIVE },
      { "a", SNAP_S },
      { "lp", { revive = H.NIL, session_revive_count = 1 } },
      { "p", UP.REVIVE_TIME_CARD, 2 },
      { "a", SNAP_S },
      { "lp", { revive = H.NIL, session_revive_count = 1,
        upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 1 } } },
    })
    assert_r(CH.REVIVE, 1, { request_id = "keep-now", mode = MD.KEEP_REVIVE, ok = true })
    local keep_card_rcpt = assert_r(CH.SHOP, 1, {
      request_id = "card-after-keep", product = UP.REVIVE_TIME_CARD, ok = true, level = 1,
    })
    assert.is_nil(keep_card_rcpt.revive_remaining_ticks)
    same({ 1, 1, {} }, {
      store.data[ACC].permanent_levels.REVIVE_TIME_CARD, #fake:outbound(CH.REVIVE),
      Host.get_account_errors().purchase,
    })
    run(p2, { { "w" }, { "a", SNAP_S } })
    eq(Formulas.reviveWaitTicks(1, 1), assert(HH.latest_snapshot_any(fake, p2).local_player.revive).total_ticks)

    -- 超时释放后的迟到幂等补入账：自动免费复活并进入后续轮次后仍 +1
    reset()
    local p3 = join()
    run(p3, {
      { "b", "card-timeout-late", UP.REVIVE_TIME_CARD },
      { "a", TO_S },
      { "lp", { revive = H.NIL, session_revive_count = 1 } },
      { "p", UP.REVIVE_TIME_CARD, 2 },
      { "a", SNAP_S },
      { "lp", { revive = H.NIL,
        upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 1 } } },
    })
    assert_r(CH.SHOP, 1, {
      request_id = "card-timeout-late", product = UP.REVIVE_TIME_CARD, ok = false, reason = RS.PURCHASE_TIMEOUT,
    })
    local late_rcpt = assert_r(CH.SHOP, 2, {
      request_id = "card-timeout-late", product = UP.REVIVE_TIME_CARD, ok = true, level = 1, max_level = 99,
    })
    assert.is_nil(late_rcpt.revive_remaining_ticks)
    same({ 1, 2, {} }, {
      store.data[ACC].permanent_levels.REVIVE_TIME_CARD, #HH.collect_channel(fake, CH.SHOP),
      Host.get_account_errors().purchase,
    })
    run(p3, { { "w" }, { "a", SNAP_S } })
    eq(Formulas.reviveWaitTicks(1, 1), assert(HH.latest_snapshot_any(fake, p3).local_player.revive).total_ticks)

    -- 满级终态保护：到账时账号已达 99/99 上限，仍转复核账本且绝不超上限加级
    reset()
    store.data[ACC].permanent_levels[UP.REVIVE_TIME_CARD] = 98
    local p4 = join()
    run(p4, { { "b", "card-maxed", UP.REVIVE_TIME_CARD } })
    store.data[ACC].permanent_levels[UP.REVIVE_TIME_CARD] = 99
    ok_t(Host.load_account(p4))
    run(p4, {
      { "p", UP.REVIVE_TIME_CARD },
      { "er", "persist_rejected", "card-maxed", RS.MAX_LEVEL },
      { "a", SNAP_S },
      { "lp", { session_revive_count = 0,
        upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 99 } } },
    })
    assert_r(CH.SHOP, 1, {
      request_id = "card-maxed", product = UP.REVIVE_TIME_CARD, ok = false, reason = RS.MAX_LEVEL,
      level = 99, max_level = 99,
    })
    eq(99, store.data[ACC].permanent_levels[UP.REVIVE_TIME_CARD])
    local requests = store.data[ACC].processed_requests
    assert.is_true(requests == nil or requests["card-maxed"] == nil)
  end)

  it("减时卡上一轮订单在已开始的下一轮等待中到账不改当前等待，持久化同步与备份重入后同死按新等级计算", function()
    -- 15s 内到账：第 A 次阵亡发起，免费复活并进入第 B 次等待后再收到 A 的付款
    local p = join()
    local wA = assert(HH.latest_snapshot_any(fake, p).local_player.revive)
    eq(Formulas.reviveWaitTicks(0, 0), wA.total_ticks)
    run(p, { { "b", "card-round-a", UP.REVIVE_TIME_CARD },
      { "a", wA.remaining_ticks * STEP_S + SNAP_S },
      { "lp", { revive = H.NIL, session_revive_count = 1 } } })
    HH.wait_until_revive_waiting(fake, p)
    local wB = assert(HH.latest_snapshot_any(fake, p).local_player.revive)
    eq(Formulas.reviveWaitTicks(1, 0), wB.total_ticks)
    run(p, { { "p", UP.REVIVE_TIME_CARD }, { "a", SNAP_S } })
    local rcpt = assert_r(CH.SHOP, 1, {
      request_id = "card-round-a", product = UP.REVIVE_TIME_CARD, ok = true, level = 1, max_level = 99,
    })
    assert.is_nil(rcpt.revive_remaining_ticks)
    local afterB = assert(HH.latest_snapshot_any(fake, p).local_player.revive)
    eq(Formulas.reviveWaitTicks(1, 0), afterB.total_ticks)
    ok_t(afterB.remaining_ticks > 0 and afterB.remaining_ticks < wB.remaining_ticks)
    run(p, { { "a", SNAP_S },
      { "lp", { upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 1 } } },
      { "c", 1, 1, nil, { REVIVE_TIME_CARD = 1 } } })
    local beforeReload = assert(HH.latest_snapshot_any(fake, p).local_player.revive)
    eq(Formulas.reviveWaitTicks(1, 0), beforeReload.total_ticks)
    local remainBeforeReload = beforeReload.remaining_ticks
    ok_t(Host.load_account(p))
    run(p, { { "a", SNAP_S } })
    local reloadedB = assert(HH.latest_snapshot_any(fake, p).local_player.revive)
    eq(Formulas.reviveWaitTicks(1, 0), reloadedB.total_ticks)
    ok_t(reloadedB.remaining_ticks > 0 and reloadedB.remaining_ticks >= remainBeforeReload - 8)
    same({ 1 }, { store.data[ACC].permanent_levels.REVIVE_TIME_CARD })
    -- 第 B 次等待结束再次阵亡进入第 C 次等待起，按新等级 1 计算等待时间
    run(p, { { "a", reloadedB.remaining_ticks * STEP_S + SNAP_S },
      { "lp", { revive = H.NIL, session_revive_count = 2 } } })
    HH.wait_until_revive_waiting(fake, p)
    local wC = assert(HH.latest_snapshot_any(fake, p).local_player.revive)
    eq(Formulas.reviveWaitTicks(2, 1), wC.total_ticks)

    -- 超时释放后的迟到补入账：超时与迟到成功都发生在已开始的第 B 次等待期间
    reset()
    local p2 = join()
    local wA2 = assert(HH.latest_snapshot_any(fake, p2).local_player.revive)
    run(p2, { { "b", "card-round-a-timeout", UP.REVIVE_TIME_CARD },
      { "a", wA2.remaining_ticks * STEP_S + SNAP_S },
      { "lp", { revive = H.NIL, session_revive_count = 1 } } })
    HH.wait_until_revive_waiting(fake, p2)
    local wB2 = assert(HH.latest_snapshot_any(fake, p2).local_player.revive)
    eq(Formulas.reviveWaitTicks(1, 0), wB2.total_ticks)
    run(p2, { { "a", TO_S - 8.3 } })
    assert_r(CH.SHOP, 1, {
      request_id = "card-round-a-timeout", product = UP.REVIVE_TIME_CARD, ok = false, reason = RS.PURCHASE_TIMEOUT,
    })
    run(p2, { { "p", UP.REVIVE_TIME_CARD } })
    local lateB = assert_r(CH.SHOP, 2, {
      request_id = "card-round-a-timeout", product = UP.REVIVE_TIME_CARD, ok = true, level = 1, max_level = 99,
    })
    assert.is_nil(lateB.revive_remaining_ticks)
    local afterB2 = assert(HH.latest_snapshot_any(fake, p2).local_player.revive)
    eq(Formulas.reviveWaitTicks(1, 0), afterB2.total_ticks)
    ok_t(afterB2.remaining_ticks > 0)
    same({ 1, 2 }, { store.data[ACC].permanent_levels.REVIVE_TIME_CARD, #HH.collect_channel(fake, CH.SHOP) })
  end)

  it("同会话跨等待轮次面板保留待确认与服务端槽位一致：旧商城单仍锁原商品并可并行新单，旧复活单终态回执释放双卡", function()
    local HINT = "已拉起支付面板，未付款稍候自动恢复，不影响购买其他商品"
    local p = join()
    local pn, nd = panel_for(p, CH.SHOP)
    ok_t(nd.revive_open_shop_button:simulate_click())
    local wA = assert(HH.latest_snapshot_any(fake, p).local_player.revive)
    run(p, { { "bp", UP.SIZE, "size-cross-round" }, { "b", "size-cross-round", UP.SIZE },
      { "a", wA.remaining_ticks * STEP_S + SNAP_S }, { "lp", { revive = H.NIL, session_revive_count = 1 } } }, pn)
    HH.wait_until_revive_waiting(fake, p)
    pn:Update(assert(HH.latest_snapshot_any(fake, p)))
    ok_t(nd.revive_open_shop_button:simulate_click())
    local pv = pn:view()
    ok_t(pv.visible and pv.shop_by_id[UP.SIZE].pending and not nd.revive_shop_SIZE_button.TouchEnabled)
    ok_t(pv.shop_by_id[UP.SPEED].enabled and nd.revive_shop_SPEED_button.TouchEnabled)
    eq(HINT, nd.revive_feedback_text.Text)
    -- 服务端旧 SIZE 槽仍占用但不同商品可并行受理；面板跨轮保持 SIZE 待确认并允许发起 SPEED。
    run(p, { { "bp", UP.SPEED, "speed-cross-round" }, { "b", "speed-cross-round", UP.SPEED } }, pn)
    ok_t(pn:view().shop_by_id[UP.SIZE].pending and pn:view().shop_by_id[UP.SPEED].pending)
    run(p, { { "p", UP.SIZE } }, pn)
    ok_t(not pn:view().shop_by_id[UP.SIZE].pending and nd.revive_shop_SIZE_button.TouchEnabled)
    ok_t(pn:view().shop_by_id[UP.SPEED].pending and not nd.revive_shop_SPEED_button.TouchEnabled)
    eq(HINT, nd.revive_feedback_text.Text)
    run(p, { { "p", UP.SPEED } }, pn)
    ok_t(not pn:view().shop_by_id[UP.SPEED].pending and nd.revive_shop_SPEED_button.TouchEnabled)
    eq("购买成功", nd.revive_feedback_text.Text)
    same({ 2, {} }, { #fake:outbound(CH.SHOP), Host.get_account_errors().purchase })

    reset()
    local p2 = join()
    local pn2, nd2 = panel_for(p2, CH.REVIVE)
    local wA2 = assert(HH.latest_snapshot_any(fake, p2).local_player.revive)
    run(p2, { { "br", MD.KEEP_REVIVE, "keep-cross-round" }, { "v", "keep-cross-round", MD.KEEP_REVIVE },
      { "a", wA2.remaining_ticks * STEP_S + SNAP_S }, { "lp", { revive = H.NIL, session_revive_count = 1 } } }, pn2)
    HH.wait_until_revive_waiting(fake, p2)
    pn2:Update(assert(HH.latest_snapshot_any(fake, p2)))
    local pv2 = pn2:view()
    ok_t(pv2.visible and pv2.modes_by_id[MD.KEEP_REVIVE].pending and pv2.modes_by_id[MD.PARADISE_COIN].pending)
    ok_t(not nd2.revive_mode_keep_revive_button.TouchEnabled and not nd2.revive_mode_paradise_coin_button.TouchEnabled)
    ok_t(nd2.revive_open_shop_button:simulate_click())
    ok_t(pv2.shop_by_id[UP.SIZE].enabled and nd2.revive_shop_SIZE_button.TouchEnabled)
    ok_t(nd2.revive_shop_back_button:simulate_click())
    eq(HINT, nd2.revive_feedback_text.Text)
    run(p2, { { "p", MD.KEEP_REVIVE },
      { "r", CH.REVIVE, 1, { request_id = "keep-cross-round", mode = MD.KEEP_REVIVE, ok = false, reason = RS.INVALID_STATE } },
      { "a", SNAP_S } }, pn2)
    local pv2_after = pn2:view()
    ok_t(pv2_after.visible and pv2_after.modes_by_id[MD.KEEP_REVIVE].enabled
      and not pv2_after.modes_by_id[MD.KEEP_REVIVE].pending and not pv2_after.modes_by_id[MD.PARADISE_COIN].pending)
    ok_t(nd2.revive_mode_keep_revive_button.TouchEnabled)
    eq("复活失败: 当前状态不可操作", nd2.revive_feedback_text.Text)
    eq(1, #fake:outbound(CH.REVIVE))
  end)

  it("付费复活离开当次复活等待后的迟到付款仍入复核账本且不触发二次复活", function()
    for _, mode in ipairs({ MD.KEEP_REVIVE, MD.PARADISE_COIN }) do
      reset()
      local p = join()
      local w = assert(HH.latest_snapshot_any(fake, p).local_player.revive)
      local rid = "late-" .. mode
      run(p, {
        { "v", rid, mode },
        { "a", w.remaining_ticks * STEP_S + SNAP_S },
        { "lp", { revive = H.NIL, session_revive_count = 1 } },
        { "w" },
        { "a", SNAP_S },
      })
      local eid = HH.latest_snapshot_any(fake, p).local_player.entity_id
      local lifetime = store.data[ACC].lifetime_revive_count
      run(p, {
        { "p", mode },
        { "er", PCI, rid, RS.INVALID_STATE },
        { "r", CH.REVIVE, 1, { request_id = rid, mode = mode, ok = false, reason = RS.INVALID_STATE } },
        { "a", SNAP_S },
      })
      local lp = assert(HH.latest_snapshot_any(fake, p)).local_player
      same({ 1, lifetime, eid, 1 }, {
        lp.session_revive_count, store.data[ACC].lifetime_revive_count, lp.entity_id,
        #fake:outbound(CH.REVIVE),
      })
      assert.is_not_nil(lp.revive)
    end
  end)
end)
