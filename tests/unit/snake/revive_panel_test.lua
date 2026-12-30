local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local UiKit = require("client.arena_panels.api")
local ArenaViewApi = require("client.arena_view.api")
local Spoke = require("common.packages.spoke.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")
local H = require("tests.support.arena_test_helpers")

local Config, LayoutUtil, Tokens = Kernel.Config, UiKit.LayoutUtil, UiKit.Tokens
local UP, MODES, REASONS, C, MT =
  Protocol.UPGRADES, Protocol.REVIVE_MODES, Protocol.REJECTION_REASONS, Tokens.COLOR, Protocol.MESSAGE_TYPES
local SHOP_ORDER = { "SNAKE_BODY", "SIZE", "SPEED", "MAGNET", "REVIVE_TIME_CARD" }
local CARD_KEYS = { "countdown_card", "summary_card", "mode_paradise_coin_card", "mode_keep_revive_card", "shop_card" }

local function make_shop(ov)
  local shop = {}
  for _, id in ipairs(SHOP_ORDER) do
    local s, x = Config.PERMANENT_UPGRADES[id], nil
    if type(ov) == "table" then x = ov[id] end
    local lv, mx, price, unavail = 0, s.MAX_LEVELS, s.PRICE_GOLD_BEANS, nil
    if x ~= nil then lv, mx, price, unavail = x[1] or 0, x[2] or mx, x[3] or price, x[4] end
    shop[id] = { level = lv, max_level = mx, price_gold_beans = price, at_max_level = lv >= mx, unavailable = unavail }
  end
  return shop
end

local function make_snap(o, wait)
  o = o or {}
  local rv = o.rev
  if rv == nil and wait then rv = { 180, { MODES.FREE, MODES.KEEP_REVIVE }, 240, 4.5, -3.25 } end
  if rv ~= nil then
    rv = {
      remaining_ticks = rv[1], total_ticks = rv[3] or 240, available_modes = rv[2] or { MODES.FREE },
      death_x_m = rv[4], death_y_m = rv[5],
      death_cause = "wall", pre_death_score = 10, pre_death_segments = 1,
    }
  end
  local shop = o.shop
  if shop == nil then
    shop = make_shop(wait and { SNAKE_BODY = { 99, 99, 5 }, SPEED = { 2, 30, 15 } })
  end
  return {
    latest_tick = o.tick or 100,
    local_player = {
      entity_id = 7, account_id = "acc-1", gold_beans = o.gold or (wait and 20 or 0),
      paradise_coins = o.coins or (wait and 80 or 0), lifetime_revive_count = 0,
      session_revive_count = o.session_revive or 0, shop = shop, revive = rv,
      upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
    },
  }
end

local function open_panel(snap, opts)
  local f = FakeUiFactory.new()
  local p, n = UiKit.RevivePanel.new(f, opts):Init(), f.nodes
  if snap ~= nil then p:Update(snap) end
  return f, p, function(k) return n["revive_" .. k] end, n
end

local function begin_ok(p, is_buy, id, req, want)
  local res
  if is_buy then res = p:begin_purchase(id, req) end
  if not is_buy then res = p:begin_revive(id, req) end
  assert.are.equal(want ~= false, res, req)
end

local function apply_r(p, is_buy, id, req, ok, extra, want)
  local r = { type = is_buy and MT.PURCHASE_RESULT or MT.REVIVE_RESULT, request_id = req, ok = ok }
  r[is_buy and "product" or "mode"] = id
  for k, v in pairs(extra or {}) do r[k] = v end
  assert.are.equal(want ~= false, p:apply_receipt(r), req)
end

local function timeout_order(p, is_buy, id, req)
  begin_ok(p, is_buy, id, req)
  apply_r(p, is_buy, id, req, false, { reason = REASONS.PURCHASE_TIMEOUT })
end

local function assert_rgba(actual, tok, label)
  assert.is_not_nil(actual, label)
  local c = actual.r ~= nil and { actual.r, actual.g, actual.b, actual.a } or actual
  assert.is_true(c[1] == tok[1] and c[2] == tok[2] and c[3] == tok[3] and c[4] == tok[4], label)
end

local function assert_btn(nd, enabled, tok, label, text)
  assert.are.equal(enabled, nd.TouchEnabled, label)
  assert_rgba(nd.Color, enabled and tok or C.BTN_DISABLED, label)
  if text ~= nil then assert.are.equal(text, nd._label.Text, label) end
end

local function assert_in(a, b, label)
  assert.is_true(a.x >= b.x - 0.001 and a.y >= b.y - 0.001
    and a.x + a.w <= b.x + b.w + 0.001 and a.y + a.h <= b.y + b.h + 0.001, label)
end

local function overlaps(a, b)
  return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
end

local function assert_stretch(nd, label)
  local st = assert(nd.StretchArea, label)
  assert.is_true(nd.Size.width > 0 and nd.Size.height > 0
    and st.top + st.bottom < nd.Size.height and st.left + st.right < nd.Size.width, label)
end

local function chk_rect(nd, sh, bg_r, seen, stretch)
  assert.is_true(nd:is_effectively_visible(), nd.name)
  local r, eng = nd:world_rect(), nd:engine_rect(sh)
  assert.is_true(r.w > 0 and r.h > 0 and r.x == eng.x and sh - r.y - r.h == eng.y, nd.name)
  assert_in(r, bg_r, nd.name)
  if stretch then assert_stretch(nd, nd.name) end
  for _, prev in ipairs(seen) do assert.is_false(overlaps(r, prev), nd.name) end
  seen[#seen + 1] = r
  return r
end

describe("client.arena_panels RevivePanel 复活等待与商城面板", function()
  it("永久强化独占页面，原路返回保留倒计时与订单，隐藏按钮不响应，往返不建点", function()
    local orders = {}
    local factory, panel, node = open_panel(make_snap(nil, true), {
      on_purchase = function(product) orders[#orders + 1] = product end,
      on_revive = function(mode) orders[#orders + 1] = mode end,
    })
    local created = factory.create_count
    local buy, keep = node("shop_SPEED_button"), node("mode_keep_revive_button")
    assert.is_false(node("shop_card"):is_effectively_visible())
    assert.is_false(buy.TouchEnabled)
    buy.OnClicked:Fire()
    assert.is_true(node("open_shop_button"):simulate_click())
    assert.is_true(node("shop_card"):is_effectively_visible())
    assert.are.equal("永久强化", node("shop_title").Text)
    assert.are.equal("6.0s", node("shop_countdown_value").Text)
    assert.is_false(node("countdown_card"):is_effectively_visible())
    assert.is_false(keep.TouchEnabled)
    keep.OnClicked:Fire()
    assert.is_true(buy:simulate_click())
    begin_ok(panel, true, UP.SPEED, "speed")
    panel:Update(make_snap({ tick = 130, rev = { 150, { MODES.KEEP_REVIVE } } }, true))
    assert.are.equal("5.0s", node("shop_countdown_value").Text)
    for _ = 1, 3 do
      assert.is_true(node("shop_back_button"):simulate_click())
      assert.is_true(keep:simulate_click())
      assert.are.equal("5.0s", node("countdown_value").Text)
      assert.is_true(node("open_shop_button"):simulate_click())
      assert_btn(buy, false, C.BTN_BLUE, "原单", "待确认")
      assert.is_false(buy:simulate_click())
    end
    assert.are.same({ UP.SPEED, MODES.KEEP_REVIVE, MODES.KEEP_REVIVE, MODES.KEEP_REVIVE }, orders)
    assert.are.equal(created, factory.create_count)
    panel:dispose()
  end)

  it("标量 Memo 只写变化倒计时、单行报价与触控、真实画幅变化", function()
    local f, p, g, raw = open_panel()
    local tree = Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(b) p:attach_spoke(b) end))
    local prod, cd, root, btn = UP.SPEED, g("countdown_value"), g("root"), g("shop_SPEED_button")
    local btn_d = {
      { "revive_shop_SPEED_button", 1 }, { "revive_shop_SPEED_button", 2 }, { "revive_shop_SPEED_button_text", 1 },
    }

    local function counts()
      local out = {}
      for name, nd in pairs(raw) do
        out[name] = {
          nd.set_text_calls, nd.set_disabled_calls, nd.set_visible_calls,
          nd.set_position_calls, nd.set_size_calls, nd.set_font_size_calls, nd.set_color_calls,
        }
      end
      return out
    end

    local function flush(base, deltas)
      tree:flush()
      assert.is_nil(tree.fault)
      if base == nil then return end
      for _, d in ipairs(deltas) do base[d[1]][d[2]] = base[d[1]][d[2]] + 1 end
      assert.are.same(base, counts())
    end

    flush()
    assert.is_true(p:Relayout(1920, 1080))
    local view = p:Update(make_snap({ rev = { 30 } }))
    assert.is_true(view.countdown_text == "1.0s" and not root.Visible)
    flush()
    assert.is_true(cd.Text == "1.0s" and root.Visible)
    local base, created, cur = counts(), f.create_count, make_snap({ rev = { 30 } })
    local item = cur.local_player.shop.SPEED
    p:Init()
    p:Update(make_snap({ rev = { 30 } }))
    cur.local_player.gold_beans, cur.local_player.paradise_coins = 999, 123
    cur.local_player.revive.remaining_ticks = 29
    p:Update(cur)
    assert.is_true(p:Relayout(1920, 1080))
    assert.is_false(p:apply_purchase_result({ product = prod, request_id = "unknown", ok = true, level = 3 }))
    flush(base, {})

    local function upd(deltas)
      p:Update(cur)
      flush(base, deltas)
    end

    cur.local_player.revive.remaining_ticks = 27
    upd({ { "revive_countdown_value", 1 } })
    assert.are.equal("0.9s", cd.Text)
    assert.is_true(g("open_shop_button"):simulate_click())
    flush()
    base = counts()
    item.level, item.price_gold_beans = 2, 42.0
    upd({ { "revive_shop_SPEED_level", 1 }, { "revive_shop_SPEED_price", 1 } })
    assert.is_true(g("shop_SPEED_level").Text == "2/30" and g("shop_SPEED_price").Text == "42")
    item.unavailable = true
    upd(btn_d)
    assert_btn(btn, false, C.BTN_BLUE, "未上架", "不可用")
    item.unavailable = false
    p:Update(cur)
    flush()
    base = counts()
    begin_ok(p, true, prod, "speed-1")
    flush(base, { btn_d[1], btn_d[2], btn_d[3], { "revive_feedback_text", 1 } })
    assert_btn(btn, false, C.BTN_BLUE, "待确认", "待确认")
    assert.are.equal("已拉起支付面板，未付款稍候自动恢复，不影响购买其他商品", g("feedback_text").Text)
    local rcpt = { product = prod, request_id = "speed-1", ok = false, reason = REASONS.NOT_FOR_SALE }
    assert.is_true(p:apply_purchase_result(rcpt))
    flush()
    assert.are.equal("购买失败: 商品未在售", g("feedback_text").Text)
    base = counts()
    assert.is_false(p:apply_purchase_result(rcpt))
    flush(base, {})
    assert.is_true(p:Relayout(720, 1280))
    flush()
    assert.is_true(root.set_size_calls > base.revive_root[5] and root.Size.width == 720 and root.Size.height == 1280)
    for _, name in ipairs({ "revive_mode_paradise_coin_effect", "revive_mode_keep_revive_effect" }) do
      assert.matches("\n", raw[name].Text)
      base[name][1] = base[name][1] + 1
    end
    for name, c in pairs(counts()) do
      for _, idx in ipairs({ 1, 2, 3, 7 }) do assert.are.equal(base[name][idx], c[idx], name) end
    end
    local portrait = counts()
    assert.is_true(p:Relayout(720, 1280))
    flush(portrait, {})
    assert.is_true(f.create_count == created and g("root") == root)
    p:dispose()
    tree:dispose()
  end)

  it("仅非投影原始字段变化时同步更新只读视图且手动树零待决零写入，展示变化正常置待决", function()
    local f, p, g = open_panel()
    local tree = Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(b) p:attach_spoke(b) end))
    local cd, speed_btn = g("countdown_value"), g("shop_SPEED_button")

    tree:flush()
    assert.is_true(p:Relayout(1920, 1080))
    local cur = make_snap({ tick = 100, session_revive = 0, rev = { 30, { MODES.FREE }, 240 } })
    p:Update(cur)
    tree:flush()
    assert.is_nil(tree.fault)
    assert.is_false(tree:has_pending())
    assert.are.equal("1.0s", cd.Text)
    local base, created = f:write_counts(), f.create_count

    -- 仅变化 remaining_ticks（30 -> 29 仍投影为 "1.0s"）、total_ticks、session_revive_count：视图即时更新且零待决。
    for _, case in ipairs({
      { tick = 101, rem = 29, total = 240, rc = 0, label = "remaining_ticks 同文案波动" },
      { tick = 102, rem = 29, total = 300, rc = 0, label = "total_ticks 变化" },
      { tick = 103, rem = 29, total = 300, rc = 1, label = "session_revive_count 无展示变化" },
      { tick = 104, rem = 28, total = 360, rc = 2, label = "三项非投影字段同帧变化" },
    }) do
      cur.latest_tick = case.tick
      cur.local_player.session_revive_count = case.rc
      cur.local_player.revive.remaining_ticks = case.rem
      cur.local_player.revive.total_ticks = case.total
      local view = p:Update(cur)
      assert.are.equal(case.rem, view.remaining_ticks, case.label)
      assert.are.equal(case.total, view.total_ticks, case.label)
      assert.are.equal(case.rc, view.session_revive_count, case.label)
      assert.are.equal("1.0s", view.countdown_text, case.label)
      assert.is_false(tree:has_pending(), case.label)
      assert.are.same(base, f:write_counts(), case.label)
    end

    -- 跨 0.1s 展示边界（28 -> 27，"1.0s" -> "0.9s"）：置待决，冲刷后仅更新倒计时文本节点。
    cur.latest_tick = 105
    cur.local_player.revive.remaining_ticks = 27
    local changed_view = p:Update(cur)
    assert.are.equal(27, changed_view.remaining_ticks)
    assert.are.equal("0.9s", changed_view.countdown_text)
    assert.is_true(tree:has_pending())
    assert.are.same(base, f:write_counts())
    tree:flush()
    assert.is_nil(tree.fault)
    assert.is_false(tree:has_pending())
    assert.are.equal("0.9s", cd.Text)
    base.revive_countdown_value.set_text = base.revive_countdown_value.set_text + 1
    assert.are.same(base, f:write_counts())

    -- 新一轮复活（session_revive_count 变化）保留待确认，按钮仍待确认直到对应终态回执才恢复可购。
    begin_ok(p, true, UP.SPEED, "req-ep-reset")
    assert.is_true(tree:has_pending())
    tree:flush()
    assert_btn(speed_btn, false, C.BTN_BLUE, "待确认", "待确认")
    cur.latest_tick = 106
    cur.local_player.session_revive_count = 3
    p:Update(cur)
    assert.is_false(tree:has_pending())
    assert.is_true(p:view().shop_by_id[UP.SPEED].pending)
    assert_btn(speed_btn, false, C.BTN_BLUE, "跨轮次仍待确认", "待确认")
    apply_r(p, true, UP.SPEED, "req-ep-reset", true, { level = 3, max_level = 30 })
    assert.is_true(tree:has_pending())
    tree:flush()
    assert.is_nil(tree.fault)
    assert.is_true(g("open_shop_button"):simulate_click())
    tree:flush()
    assert_btn(speed_btn, true, C.BTN_BLUE, "终态回执后恢复可购", "购买")
    assert.are.equal("购买成功", g("feedback_text").Text)
    assert.are.equal(created, f.create_count)
    p:dispose()
    tree:dispose()
  end)

  it("Init 在真实父子容器内创建全量节点、登记资产与 Token，且只读视图枚举不泄漏底表", function()
    local f, p, g = open_panel()
    local first_cnt, root, mask, bg, btn_cnt = f.create_count, g("root"), g("modal_mask"), g("modal_bg"), 0
    assert.is_true(first_cnt >= 50 and root.kind == "EUILayout" and root.parent == nil and mask.parent == root
      and bg.parent == root and mask.Image == "official://image/14588" and mask.Image == Tokens.ASSET.MODAL_MASK
      and mask.Opacity == Tokens.OPACITY.MODAL_MASK and mask.LocalZOrder == Tokens.Z.MODAL_MASK
      and mask.TouchEnabled and mask.SwallowTouchEnabled and Tokens.ASSET_META[mask.Image] ~= nil
      and bg.Image == "official://image/31003" and bg.Image == Tokens.ASSET.MODAL_PANEL
      and bg.LocalZOrder == Tokens.Z.MODAL_PANEL and Tokens.ASSET_META[bg.Image] ~= nil
      and g("penalty_card") == nil and g("penalty_text") == nil
      and g("mode_free_card") == nil and g("mode_free_button") == nil)
    assert.are.same(Tokens.STRETCH.MODAL_PANEL, bg._raw_stretch)
    for _, nd in ipairs(f.order) do
      assert.is_true(not nd.Visible and not nd:is_effectively_visible(), nd.name)
      if nd.is_button == true then
        btn_cnt = btn_cnt + 1
        assert.is_true(nd.Image == "official://image/11081" and nd.Image ~= "official://image/10049"
          and nd.Image ~= "official://image/10047" and nd.LocalZOrder == Tokens.Z.MODAL_CONTENT
          and nd._label ~= nil and nd._label.parent == nd, nd.name)
        assert.are.same(Tokens.STRETCH.BUTTON, nd._raw_stretch)
      end
    end
    for _, key in ipairs(CARD_KEYS) do
      local card = g(key)
      assert.is_true(card.kind == "EUIImage" and card.parent == bg and card.Image == "official://image/11081"
        and card.LocalZOrder == Tokens.Z.MODAL_CARD and Tokens.ASSET_META[card.Image] ~= nil, key)
      assert.are.same(Tokens.STRETCH.SUB_CARD, card._raw_stretch)
      assert_rgba(card.Color, C.CARD_CREAM, key)
    end
    for _, grp in ipairs({
      { "countdown_card", "countdown_caption", "countdown_value", "death_cause" },
      { "summary_card", "summary_score", "summary_segments", "summary_skill", "countdown_effect", "summary_rules" },
      { "mode_paradise_coin_card", "mode_paradise_coin_effect" },
      { "mode_keep_revive_card", "mode_keep_revive_effect" },
      { "shop_card", "shop_SNAKE_BODY_name", "shop_SNAKE_BODY_button" },
      { "modal_bg", "shop_title", "feedback_text" },
    }) do
      for i = 2, #grp do assert.are.equal(g(grp[1]), g(grp[i]).parent, grp[i]) end
    end
    assert.are.equal(9, btn_cnt)
    for _, b in ipairs({
      { g("mode_paradise_coin_button"), C.BTN_GOLD, C.BTN_GOLD_TEXT, "复活" },
      { g("shop_SNAKE_BODY_button"), C.BTN_BLUE, C.BTN_BLUE_TEXT, "商城" },
    }) do
      assert_btn(b[1], false, b[2], b[4])
      assert_rgba(b[1]._label.TextColor, b[3], b[4])
    end
    p:Init()
    assert.are.equal(first_cnt, f.create_count)
    local noop = function() end
    assert.has_error(function() UiKit.RevivePanel.new(nil) end)
    assert.has_error(function() UiKit.RevivePanel.new({ create_label = noop, create_button = noop }) end)
    local view = p:Update(make_snap(nil, true))
    for _, proxy in ipairs({ view, view.shop_by_id.SPEED, view.modes_by_id.paradise_coin }) do
      local _, cnt = H.assert_read_only_pairs(proxy)
      assert.is_true(cnt > 0)
    end
    p:dispose()
  end)

  it("Update 原地刷新文案、有效可见性、触控状态与基于 model enabled 的点击 gate", function()
    local req_rev, req_buy = {}, {}
    local f, p, g = open_panel(make_snap(nil, true), {
      on_revive = function(m) req_rev[#req_rev + 1] = m end,
      on_purchase = function(pr) req_buy[#req_buy + 1] = pr end,
    })
    local init_cnt, gold, cd = f.create_count, Protocol.CURRENCIES.GOLD_BEANS, g("countdown_value")
    local card_btn, body_btn = g("shop_REVIVE_TIME_CARD_button"), g("shop_SNAKE_BODY_button")
    local coin_btn, keep_btn = g("mode_paradise_coin_button"), g("mode_keep_revive_button")
    local speed_btn = g("shop_SPEED_button")
    for _, nd in ipairs(f.order) do
      local on_waiting = not nd.name:match("^revive_shop_")
      assert.are.equal(on_waiting, nd:is_effectively_visible(), nd.name)
    end
    local wv = p:view()
    assert.is_true(wv.remaining_ticks == 180 and wv.total_ticks == 240 and #wv.modes == 2
      and wv.modes[1].id == "paradise_coin" and wv.modes[2].id == "keep_revive" and #wv.shop == #SHOP_ORDER
      and g("modal_mask").TouchEnabled and g("modal_mask").SwallowTouchEnabled
      and not g("countdown_caption").TouchEnabled and g("gold_beans_value") == nil and g("paradise_coins_value") == nil)
    assert.has_error(function() wv.modes[1].enabled = true end)
    for i, id in ipairs(SHOP_ORDER) do assert.are.equal(id, wv.shop[i].id) end
    for _, pair in ipairs({
      { "countdown_value", "6.0s" }, { "countdown_caption", "免费复活倒计时" },
      { "summary_skill", "无" },
      { "countdown_effect", "免费复活：重置本局成长与持有技能" },
      { "summary_rules", "所有复活均保留永久强化，清除临时 Buff" },
      { "mode_paradise_coin_effect", "立即复活，重置本局成长与持有技能" },
      { "mode_keep_revive_effect", "立即复活，保留本局成长与持有技能" },
      { "auto_hint", "倒计时结束后自动免费复活" },
      { "mode_paradise_coin_status", "不可用" }, { "mode_keep_revive_status", "" },
      { "mode_paradise_coin_price", "100" }, { "mode_keep_revive_price", "5" },
      { "shop_SNAKE_BODY_name", "永久蛇身" }, { "shop_SNAKE_BODY_price", "5" },
      { "shop_SNAKE_BODY_level", "99/99" }, { "shop_SNAKE_BODY_status", "出生蛇身 +1 节" },
      { "shop_SPEED_level", "2/30" }, { "shop_SPEED_price", "15" }, { "shop_SPEED_status", "出生速度 +10%" },
    }) do assert.are.equal(pair[2], g(pair[1]).Text, pair[1]) end
    assert_btn(coin_btn, false, C.BTN_GOLD, "乐园币", "乐园币复活")
    assert_btn(keep_btn, true, C.BTN_GOLD, "保级", "保级复活")
    assert.is_true(g("open_shop_button"):simulate_click())
    assert_btn(body_btn, false, C.BTN_BLUE, "蛇身", "已满级")
    assert_btn(speed_btn, true, C.BTN_BLUE, "加速", "购买")
    assert.is_false(body_btn:simulate_click())

    assert.is_true(card_btn:simulate_click())
    assert.are.same({ UP.REVIVE_TIME_CARD }, req_buy)
    begin_ok(p, true, UP.REVIVE_TIME_CARD, "buy-card-1")
    assert_btn(card_btn, false, C.BTN_BLUE, "减时卡", "待确认")
    assert.is_false(card_btn:simulate_click())
    assert.is_true(g("shop_REVIVE_TIME_CARD_status").Text == "复活等待 -5s" and cd.Text == "6.0s")
    apply_r(p, true, UP.REVIVE_TIME_CARD, "wrong-buy-req", true,
      { level = 9, max_level = 99, currency = gold, balance = 1, revive_remaining_ticks = 0 }, false)
    assert_btn(card_btn, false, C.BTN_BLUE, "减时卡")
    assert.are.equal("0/99", g("shop_REVIVE_TIME_CARD_level").Text)
    apply_r(p, true, UP.REVIVE_TIME_CARD, "buy-card-1", true,
      { level = 1, max_level = 99, cost = 5, currency = gold, balance = 15, revive_remaining_ticks = 0 })
    assert_btn(card_btn, true, C.BTN_BLUE, "减时卡")
    assert_btn(coin_btn, false, C.BTN_GOLD, "乐园币")
    assert.is_true(g("shop_REVIVE_TIME_CARD_level").Text == "1/99" and cd.Text == "0.0s"
      and g("mode_paradise_coin_status").Text == "不可用" and g("feedback_text").Text == "购买成功")
    p:Update(make_snap({ shop = make_shop({ SPEED = { 2, 30, 15 } }) }, true))
    assert.is_true(g("shop_REVIVE_TIME_CARD_level").Text == "1/99" and cd.Text == "0.0s")
    assert_btn(coin_btn, false, C.BTN_GOLD, "乐园币")

    local fail_ex = { reason = REASONS.INSUFFICIENT_FUNDS, level = 9, max_level = 30, currency = gold, balance = 77 }
    for _, sp in ipairs({
      { "buy-speed-fail", fail_ex }, { "buy-speed-retry", { reason = REASONS.INSUFFICIENT_FUNDS } },
    }) do
      begin_ok(p, true, UP.SPEED, sp[1])
      assert_btn(speed_btn, false, C.BTN_BLUE, "加速")
      apply_r(p, true, UP.SPEED, sp[1], false, sp[2])
      assert.is_true(g("shop_SPEED_level").Text == "2/30"
        and g("feedback_text").Text == "购买失败: 余额不足" and not p:view().shop_by_id.SPEED.pending)
      assert_btn(speed_btn, true, C.BTN_BLUE, "加速")
    end

    assert.is_true(g("shop_back_button"):simulate_click())
    assert.is_true(keep_btn:simulate_click())
    assert.are.same({ MODES.KEEP_REVIVE }, req_rev)
    begin_ok(p, false, MODES.KEEP_REVIVE, "rev-1")
    assert_btn(keep_btn, false, C.BTN_GOLD, "保级")
    assert.is_false(keep_btn:simulate_click())
    assert.are.equal("待确认", g("mode_keep_revive_status").Text)
    apply_r(p, false, MODES.KEEP_REVIVE, "rev-other", true, nil, false)
    assert.is_true(p:view().visible and g("mode_keep_revive_status").Text == "待确认")
    assert_btn(keep_btn, false, C.BTN_GOLD, "保级")
    assert.is_false(keep_btn:simulate_click())
    apply_r(p, false, MODES.KEEP_REVIVE, "rev-1", false, { reason = REASONS.INSUFFICIENT_FUNDS })
    assert.is_true(p:view().visible and g("feedback_text").Text == "复活失败: 余额不足")
    assert_btn(keep_btn, true, C.BTN_GOLD, "保级")
    begin_ok(p, false, MODES.KEEP_REVIVE, "rev-1b")
    assert.is_false(keep_btn.TouchEnabled)
    apply_r(p, false, MODES.KEEP_REVIVE, "rev-1b", true)
    assert.is_true(not cd.Visible and not g("countdown_card").Visible
      and not g("countdown_effect").Visible and not card_btn.Visible)
    for _, nd in ipairs(f.order) do assert.is_false(nd:is_effectively_visible(), nd.name) end
    assert.is_true(f.create_count == init_cnt and g("countdown_value") == cd)

    local ready = p:Update(make_snap({
      tick = 340, gold = 50, coins = 100, rev = { 0, { MODES.FREE, MODES.PARADISE_COIN } },
      shop = make_shop({
        SNAKE_BODY = { 99, 99, 5 }, SPEED = { 3, 30, 15 }, SIZE = { 30, 30, 10 },
        MAGNET = { 1, 30, 20, true }, REVIVE_TIME_CARD = { 2, 99, 5 },
      }),
    }))
    assert.is_true(cd:is_effectively_visible() and cd.Text == "0.0s" and g("mode_paradise_coin_price").Text == "100"
      and g("mode_paradise_coin_status").Text == "" and g("mode_keep_revive_status").Text == "不可用")
    assert_btn(coin_btn, true, C.BTN_GOLD, "乐园币", "乐园币复活")
    assert_btn(keep_btn, false, C.BTN_GOLD, "保级")
    assert.is_true(g("open_shop_button"):simulate_click())
    for i, s in ipairs({
      { "SNAKE_BODY", "永久蛇身", "5", "99/99", "出生蛇身 +1 节", "已满级", true },
      { "SIZE", "永久变大", "10", "30/30", "体型间距 +10%", "已满级", true },
      { "SPEED", "永久加速", "15", "3/30", "出生速度 +10%", "购买", false },
      { "MAGNET", "永久吸力", "20", "1/30", "吸收半径 +0.5m", "不可用", true },
      { "REVIVE_TIME_CARD", "减时卡", "5", "2/99", "复活等待 -5s", "购买", false },
    }) do
      local k = "shop_" .. s[1]
      local icon = g(k .. "_price_icon")
      assert.is_true(icon ~= nil and icon.Image == Tokens.ASSET.ICON_GOLD_BEAN, k)
      assert.are.same({ w = 156, h = 156, icon = true }, Tokens.ASSET_META[icon.Image])
      assert_rgba(icon.Color, Tokens.COLOR.TINT_WHITE, k)
      assert.is_true(icon.parent == g("shop_card") and icon:is_effectively_visible() and not icon.TouchEnabled, k)
      assert.is_true(ready.shop[i].id == s[1] and g(k .. "_name").Text == s[2]
        and g(k .. "_price").Text == s[3] and g(k .. "_level").Text == s[4] and g(k .. "_status").Text == s[5])
      assert_btn(g(k .. "_button"), not s[7], C.BTN_BLUE, s[2], s[6])
    end
    begin_ok(p, true, UP.SNAKE_BODY, "req-max", false)
    assert.has_error(function() ready.remaining_ticks = 1 end)
    assert.has_error(function() ready.shop_by_id.SPEED.enabled = false end)
    assert.are.equal(init_cnt, f.create_count)
  end)

  it("两张付费复活卡以原色货币图标和配置金额展示价格", function()
    local _, _, g = open_panel(make_snap({
      rev = { 180, { MODES.FREE, MODES.PARADISE_COIN, MODES.KEEP_REVIVE } },
    }))
    for _, expected in ipairs({
      { mode = MODES.PARADISE_COIN, image = "official://image/15056", amount = "100" },
      { mode = MODES.KEEP_REVIVE, image = "official://image/15055", amount = "5" },
    }) do
      local prefix = "mode_" .. expected.mode
      local icon = assert(g(prefix .. "_price_icon"), prefix)
      assert.are.equal(expected.image, icon.Image, prefix)
      assert.is_not_nil(Tokens.ASSET_META[icon.Image], prefix)
      assert.are.same({ w = 156, h = 156, icon = true }, Tokens.ASSET_META[expected.image])
      assert_rgba(icon.Color, Tokens.COLOR.TINT_WHITE, prefix)
      assert.is_true(icon.parent == g(prefix .. "_card"))
      assert.is_true(icon:is_effectively_visible() and not icon.TouchEnabled)
      assert.are.equal(expected.amount, g(prefix .. "_price").Text)
    end
  end)

  it("异步回执状态机：乐园币/失败反馈/超时旧单/乱序双确认/迟到复活/旧世代减时卡/pending 互锁", function()
    local card_prod, coin_rev = UP.REVIVE_TIME_CARD, { 90, { MODES.PARADISE_COIN } }
    local _, p, g = open_panel(make_snap({ tick = 200, gold = 5, coins = 100, rev = coin_rev }))
    assert_btn(g("mode_paradise_coin_button"), true, C.BTN_GOLD, "乐园币")
    begin_ok(p, false, MODES.PARADISE_COIN, "coin-rev-1")
    assert_btn(g("mode_paradise_coin_button"), false, C.BTN_GOLD, "乐园币")
    apply_r(p, false, MODES.PARADISE_COIN, "coin-rev-1", true)
    assert.is_true(not g("root"):is_effectively_visible() and not p:view().visible
      and not p:view().modes_by_id.paradise_coin.pending and not g("mode_paradise_coin_button").TouchEnabled
      and p:view().feedback_text == "复活成功" and g("feedback_text").Text == "复活成功")
    p:Update(make_snap({ tick = 200, rev = coin_rev }))
    assert.is_true(not p:view().visible and not g("root"):is_effectively_visible())
    p:Update(make_snap({ tick = 201, coins = 100, rev = coin_rev }))
    assert.is_true(g("root"):is_effectively_visible() and p:view().visible
      and p:view().feedback_text == "" and g("feedback_text").Text == "")

    _, p, g = open_panel(make_snap({ tick = 100, rev = { 180 } }))
    begin_ok(p, true, UP.SPEED, "buy-insufficient")
    apply_r(p, true, UP.SPEED, "buy-insufficient", false, { reason = REASONS.INSUFFICIENT_FUNDS })
    assert.are.equal("购买失败: 余额不足", g("feedback_text").Text)
    p:Update(make_snap({ tick = 101, rev = { 180 } }))
    assert.are.equal("购买失败: 余额不足", g("feedback_text").Text)
    p:Update(make_snap({ tick = 102 }))
    assert.is_false(p:view().visible)
    p:Update(make_snap({ tick = 103, rev = { 180 } }))
    assert.is_true(p:view().visible and g("feedback_text").Text == "")

    _, p, g = open_panel(make_snap(nil, true))
    for _, sp in ipairs({
      { true, UP.SPEED, "speed", "shop_SPEED_button", { level = 3, max_level = 30 } },
      { false, MODES.KEEP_REVIVE, "keep", "mode_keep_revive_button" },
    }) do
      local is_buy, id, pfx, bkey, ex = sp[1], sp[2], sp[3], sp[4], sp[5]
      assert.is_true(g(is_buy and "open_shop_button" or "shop_back_button"):simulate_click())
      timeout_order(p, is_buy, id, pfx .. "-old")
      assert.is_true(g(bkey).TouchEnabled)
      begin_ok(p, is_buy, id, pfx .. "-new")
      apply_r(p, is_buy, id, pfx .. "-old", true, ex)
      if is_buy then
        assert.is_true(p:view().shop_by_id[id].level == 3
          and g("feedback_text").Text == "已拉起支付面板，未付款稍候自动恢复，不影响购买其他商品"
          and p:view().shop_by_id[id].pending and not g(bkey).TouchEnabled)
      else
        assert.is_true(not p:view().visible and p:view().modes_by_id[id].pending)
      end
      apply_r(p, is_buy, id, pfx .. "-old", true, ex, false)
      apply_r(p, is_buy, id, pfx .. "-new", false, { reason = REASONS.CONFLICT })
      if is_buy then assert.is_true(g(bkey).TouchEnabled) end
      if not is_buy then assert.is_false(p:view().modes_by_id[id].pending) end
    end

    local function csnap(tick, lv, rem)
      return make_snap({
        tick = tick, rev = { rem, { MODES.FREE }, 180 }, shop = make_shop({ [card_prod] = { lv, 99, 5 } }),
      })
    end

    local nr = { entity_id = 7, level = 99, max_level = 99, revive_remaining_ticks = 0 }
    local or_ = { entity_id = 7, level = 98, max_level = 99, revive_remaining_ticks = 30 }
    for _, by_snap in ipairs({ false, true }) do
      _, p, g = open_panel(csnap(100, 10, 180))
      assert.is_true(g("open_shop_button"):simulate_click())
      timeout_order(p, true, card_prod, "card-old")
      assert.is_true(g("shop_REVIVE_TIME_CARD_button").TouchEnabled)
      begin_ok(p, true, card_prod, "card-new")
      if by_snap then
        p:Update(csnap(101, 99, 0))
      else
        apply_r(p, true, card_prod, "card-new", true, nr)
        p:Update(csnap(100, 10, 180))
      end
      local b4, lv4, cd4 = g("shop_REVIVE_TIME_CARD_button"), g("shop_REVIVE_TIME_CARD_level"), g("countdown_value")
      assert.is_true(lv4.Text == "99/99" and cd4.Text == "0.0s" and not b4.TouchEnabled)
      apply_r(p, true, card_prod, "card-old", true, or_)
      assert.is_true(lv4.Text == "99/99" and cd4.Text == "0.0s" and not b4.TouchEnabled)
      apply_r(p, true, card_prod, "card-old", true, or_, false)
      if by_snap then
        assert.is_true(p:view().shop_by_id[card_prod].pending)
        apply_r(p, true, card_prod, "card-new", true, nr)
      end
      assert.is_false(p:view().shop_by_id[card_prod].pending)
      begin_ok(p, true, card_prod, "card-at-max", false)
    end

    _, p = open_panel(make_snap(nil, true))
    timeout_order(p, false, MODES.KEEP_REVIVE, "revive-old")
    p:Update(make_snap({ tick = 101, session_revive = 1 }, true))
    apply_r(p, false, MODES.KEEP_REVIVE, "revive-old", true, { entity_id = 7 })
    assert.is_true(p:view().visible and p:view().remaining_ticks == 180)
    apply_r(p, false, MODES.KEEP_REVIVE, "revive-old", true, { entity_id = 7 }, false)

    _, p = open_panel(make_snap(nil, true))
    timeout_order(p, true, card_prod, "old-card")
    p:Update(make_snap({ tick = 101 }))
    p:Update(make_snap({ tick = 102 }, true))
    begin_ok(p, true, card_prod, "new-card")
    apply_r(p, true, card_prod, "old-card", true, {
      entity_id = 7, level = 2, max_level = 99, revive_remaining_ticks = 0,
    })
    local pv = p:view()
    assert.is_true(pv.shop_by_id[card_prod].level == 2 and pv.remaining_ticks == 180
      and pv.shop_by_id[card_prod].pending and not pv.modes_by_id[MODES.PARADISE_COIN].enabled)

    _, p, g = open_panel(make_snap({
      tick = 100, gold = 100, coins = 100, rev = { 180, { MODES.PARADISE_COIN, MODES.KEEP_REVIVE } },
    }))
    local kb, cb = g("mode_keep_revive_button"), g("mode_paradise_coin_button")
    for _, b in ipairs({ { kb, true }, { cb, true } }) do assert_btn(b[1], b[2], C.BTN_GOLD, "初态") end
    assert.are.equal("", g("mode_keep_revive_status").Text)
    assert.are.equal("", g("mode_paradise_coin_status").Text)
    begin_ok(p, false, MODES.KEEP_REVIVE, "keep-lock-1")
    assert.are.equal("待确认", g("mode_keep_revive_status").Text)
    assert.are.equal("待确认", g("mode_paradise_coin_status").Text)
    for _, b in ipairs({ { kb, false }, { cb, false } }) do assert_btn(b[1], b[2], C.BTN_GOLD, "锁态") end
    assert.is_true(p:view().modes_by_id[MODES.KEEP_REVIVE].pending
      and p:view().modes_by_id[MODES.PARADISE_COIN].pending)
    assert.is_false(cb:simulate_click())
    begin_ok(p, false, MODES.PARADISE_COIN, "coin-lock-2", false)
    apply_r(p, false, MODES.KEEP_REVIVE, "keep-lock-1", false, { reason = REASONS.INSUFFICIENT_FUNDS })
    for _, b in ipairs({ { cb, true }, { kb, true } }) do assert_btn(b[1], b[2], C.BTN_GOLD, "恢复") end
    assert.are.equal("", g("mode_keep_revive_status").Text)
    assert.are.equal("", g("mode_paradise_coin_status").Text)
  end)

  it("多槽待确认互不阻塞：商城按商品独立、复活组双卡同时待确认，底部展示非报错等待提示", function()
    local HINT = "已拉起支付面板，未付款稍候自动恢复，不影响购买其他商品"
    local rev = { 180, { MODES.PARADISE_COIN, MODES.KEEP_REVIVE } }
    local _, p, g = open_panel(make_snap({ tick = 100, gold = 200, coins = 100, rev = rev }))
    local kb, cb = g("mode_keep_revive_button"), g("mode_paradise_coin_button")
    local size_b, speed_b, magnet_b = g("shop_SIZE_button"), g("shop_SPEED_button"), g("shop_MAGNET_button")

    -- 任一付费复活待确认时双卡同时置灰待确认，不阻塞永久强化购买
    begin_ok(p, false, MODES.KEEP_REVIVE, "keep-1")
    for _, b in ipairs({ { kb, false }, { cb, false } }) do assert_btn(b[1], b[2], C.BTN_GOLD, "复活锁") end
    assert.are.equal("待确认", g("mode_keep_revive_status").Text)
    assert.are.equal("待确认", g("mode_paradise_coin_status").Text)
    assert.is_true(g("feedback_text").Text == HINT)
    assert.is_true(g("open_shop_button"):simulate_click())
    begin_ok(p, true, UP.SIZE, "size-while-keep")
    begin_ok(p, true, UP.SPEED, "speed-while-keep")
    assert_btn(size_b, false, C.BTN_BLUE, "尺寸待确认", "待确认")
    assert_btn(speed_b, false, C.BTN_BLUE, "速度待确认", "待确认")
    assert_btn(magnet_b, true, C.BTN_BLUE, "其他商品可购", "购买")
    apply_r(p, false, MODES.KEEP_REVIVE, "keep-1", false, { reason = REASONS.INSUFFICIENT_FUNDS })
    assert.is_true(g("shop_back_button"):simulate_click())
    for _, b in ipairs({ { kb, true }, { cb, true } }) do assert_btn(b[1], b[2], C.BTN_GOLD, "复活恢复") end
    assert.is_true(g("open_shop_button"):simulate_click())
    assert_btn(magnet_b, true, C.BTN_BLUE, "强化仍可购", "购买")
    apply_r(p, true, UP.SIZE, "size-while-keep", true, { level = 1, max_level = 30 })
    apply_r(p, true, UP.SPEED, "speed-while-keep", true, { level = 1, max_level = 30 })
    assert_btn(size_b, true, C.BTN_BLUE, "尺寸恢复", "购买")
    assert_btn(speed_b, true, C.BTN_BLUE, "速度恢复", "购买")

    -- 永久强化待确认不阻塞两张付费复活卡；不同商品各自待确认互不阻塞
    begin_ok(p, true, UP.SIZE, "size-2")
    assert.is_true(g("feedback_text").Text == HINT)
    begin_ok(p, true, UP.SPEED, "speed-2")
    assert_btn(magnet_b, true, C.BTN_BLUE, "磁力仍可购", "购买")
    assert_btn(size_b, false, C.BTN_BLUE, "尺寸仍待确认", "待确认")
    assert_btn(speed_b, false, C.BTN_BLUE, "速度仍待确认", "待确认")
    assert.is_true(g("shop_back_button"):simulate_click())
    assert.is_true(cb.TouchEnabled and kb.TouchEnabled)
    begin_ok(p, false, MODES.PARADISE_COIN, "coin-2")
    for _, b in ipairs({ { kb, false }, { cb, false } }) do assert_btn(b[1], b[2], C.BTN_GOLD, "复活组锁") end
    assert.are.equal("待确认", g("mode_keep_revive_status").Text)
    assert.are.equal("待确认", g("mode_paradise_coin_status").Text)
    apply_r(p, true, UP.SIZE, "size-2", true, { level = 2, max_level = 30 })
    assert.is_true(g("open_shop_button"):simulate_click())
    assert_btn(size_b, true, C.BTN_BLUE, "尺寸先恢复", "购买")
    assert_btn(speed_b, false, C.BTN_BLUE, "速度仍锁", "待确认")
    assert.is_true(g("shop_back_button"):simulate_click())
    assert_btn(cb, false, C.BTN_GOLD, "复活仍锁")
    assert.are.equal(HINT, g("feedback_text").Text)
    apply_r(p, true, UP.SPEED, "speed-2", true, { level = 2, max_level = 30 })
    assert.are.equal(HINT, g("feedback_text").Text)
    apply_r(p, false, MODES.PARADISE_COIN, "coin-2", false, { reason = REASONS.INSUFFICIENT_FUNDS })
    for _, b in ipairs({ { kb, true }, { cb, true } }) do assert_btn(b[1], b[2], C.BTN_GOLD, "复活组恢复") end
    assert.are.equal("复活失败: 余额不足", g("feedback_text").Text)
  end)

  it("同一会话跨等待轮次保留商城与复活待确认并持续提示，会话结束或切换账号才清理", function()
    local HINT = "已拉起支付面板，未付款稍候自动恢复，不影响购买其他商品"
    local rev = { 180, { MODES.PARADISE_COIN, MODES.KEEP_REVIVE } }
    local _, p, g = open_panel(make_snap({ tick = 100, gold = 200, coins = 100, rev = rev }))
    local kb, size_b = g("mode_keep_revive_button"), g("shop_SIZE_button")
    begin_ok(p, false, MODES.KEEP_REVIVE, "keep-cross")
    begin_ok(p, true, UP.SIZE, "size-cross")
    assert.is_true(g("feedback_text").Text == HINT)
    local snap_b = make_snap({ tick = 200, gold = 200, coins = 100, rev = rev, session_revive = 1 })
    p:Update(snap_b)
    local pv = p:view()
    assert.is_true(pv.visible and pv.modes_by_id[MODES.KEEP_REVIVE].pending and pv.shop_by_id[UP.SIZE].pending
      and not kb.TouchEnabled and not size_b.TouchEnabled and g("feedback_text").Text == HINT)
    assert.is_true(pv.shop_by_id[UP.SPEED].enabled)
    -- 上一轮复活回执到达后商城仍待确认，底部继续提示等待；随后商城回执到达才显示其终态反馈。
    apply_r(p, false, MODES.KEEP_REVIVE, "keep-cross", true)
    pv = p:view()
    assert.is_true(pv.visible and not pv.modes_by_id[MODES.KEEP_REVIVE].pending and kb.TouchEnabled
      and pv.shop_by_id[UP.SIZE].pending and not size_b.TouchEnabled and g("feedback_text").Text == HINT)
    apply_r(p, true, UP.SIZE, "size-cross", true, { level = 1, max_level = 30 })
    assert.is_true(g("open_shop_button"):simulate_click())
    pv = p:view()
    assert.is_true(not pv.shop_by_id[UP.SIZE].pending and size_b.TouchEnabled
      and pv.shop_by_id[UP.SIZE].level == 1 and g("feedback_text").Text == "购买成功")

    -- 会话结束清空待确认与终态反馈。
    begin_ok(p, true, UP.SPEED, "speed-session-end")
    p:Update({ latest_tick = 201 })
    assert.is_true(not p:view().visible and not p:view().shop_by_id[UP.SPEED].pending
      and g("feedback_text").Text == "")
    p:Update(make_snap({ tick = 202, gold = 200, coins = 100, rev = rev, session_revive = 2 }))
    assert.is_true(p:view().shop_by_id[UP.SPEED].enabled and g("feedback_text").Text == "")

    -- 切换账号清空旧账号待确认。
    begin_ok(p, true, UP.SIZE, "size-old-account")
    local other = make_snap({ tick = 203, gold = 200, coins = 100, rev = rev, session_revive = 2 })
    other.local_player.account_id = "acc-2"
    p:Update(other)
    assert.is_true(not p:view().shop_by_id[UP.SIZE].pending and p:view().shop_by_id[UP.SIZE].enabled
      and g("feedback_text").Text == "")
  end)

  it("多画幅几何、反馈安全留白、引擎换算、字号资产与非法 Relayout 回退均正确", function()
    assert.has_error(function() UiKit.RevivePanel.new(FakeUiFactory.new()):Relayout(1920, 1080) end)
    local measured, frame = {}, UiKit.Layout.new_frame()
    for _, sp in ipairs({
      { 1920, 1080, 1, 40, 32, 28, 32, 24 }, { 720, 1280, 0.55, 22, 18, 16, 18, 16 },
      { 960, 540, 0.55, 22, 18, 16, 18, 16 },
      { 2402, 1080, 1, 40, 32, 28, 32, 24 }, { 1920, 1440 },
    }) do
      local sw, sh = sp[1], sp[2]
      local f, p, g = open_panel()
      assert.is_true(p:Relayout(sw, sh))
      p:Update(make_snap(nil, true))
      assert.is_true(UiKit.Layout.compute_into(sw, sh, frame))
      local full = { x = 0, y = 0, w = sw, h = sh }
      local bg_r, fb_r = g("modal_bg"):world_rect(), g("feedback_text"):world_rect()
      assert.are.same(full, bg_r)

      assert_in(fb_r, bg_r, sw .. "x" .. sh)
      assert.is_true(fb_r.y >= frame.modal_top - 0.001 and g("feedback_text").TextHorizontalAlignment == "center"
        and bg_r.y + bg_r.h - (fb_r.y + fb_r.h) >= LayoutUtil.round4(40 * frame.scale) - 0.001)
      for _, key in ipairs({ "shop_card", "countdown_card", "mode_keep_revive_card" }) do
        assert.is_false(overlaps(fb_r, g(key):world_rect()), key)
      end
      if sp[3] ~= nil then
        assert.are.equal(sp[3], frame.scale)
        assert.are.same({ full, full }, { g("root"):world_rect(), g("modal_mask"):world_rect() })
        assert.are_not.equal(LayoutUtil.round4(720 * frame.scale), bg_r.h)
        assert_stretch(g("modal_bg"), "底板")
        H.assert_fields(g("modal_mask"):engine_rect(sh), full)
        H.assert_fields(g("modal_bg"):engine_rect(sh), { x = 0, y = 0 })
        local card_rects, texts = {}, {}
        for _, key in ipairs(CARD_KEYS) do
          if key ~= "shop_card" then chk_rect(g(key), sh, bg_r, card_rects, true) end
        end
        local cdr, summary, cr, kr = card_rects[1], card_rects[2], card_rects[3], card_rects[4]
        assert.is_true(g("open_shop_button"):simulate_click())
        local sr = chk_rect(g("shop_card"), sh, bg_r, {}, true)
        local title_r = g("shop_title"):world_rect()
        assert.is_true(cdr.y + cdr.h < summary.y and summary.y + summary.h < cr.y and title_r.y + title_r.h < sr.y
          and sr.y + sr.h < fb_r.y and cr.y == kr.y and cr.x + cr.w < kr.x and cr.y + cr.h < fb_r.y
          and g("shop_SIZE_name"):world_rect().y < g("shop_SPEED_name"):world_rect().y
          and g("shop_SPEED_name"):world_rect().y < g("shop_MAGNET_name"):world_rect().y)
        local tf, sf, bf, btf, cf = sp[4], sp[5], sp[6], sp[7], sp[8]
        assert.is_true(g("countdown_caption").FontSize == tf and g("countdown_value").FontSize == tf
          and g("shop_title").FontSize == tf
          and g("shop_SNAKE_BODY_name").FontSize == sf and g("shop_SNAKE_BODY_price").FontSize == sf
          and g("shop_SNAKE_BODY_level").FontSize == sf and g("mode_paradise_coin_label").FontSize == sf
          and g("mode_keep_revive_label").FontSize == sf and g("mode_paradise_coin_price").FontSize == sf
          and g("countdown_effect").FontSize == bf and g("mode_paradise_coin_effect").FontSize == bf
          and g("mode_keep_revive_effect").FontSize == bf and g("shop_SNAKE_BODY_status").FontSize == bf
          and g("feedback_text").FontSize == bf
          and g("shop_SNAKE_BODY_button")._label.FontSize == btf
          and g("mode_paradise_coin_button")._label.FontSize == btf
          and g("death_cause").FontSize == tf and g("mode_paradise_coin_status").FontSize == cf
          and tf >= UiKit.Layout.MIN_FONT_SIZE and sf >= UiKit.Layout.MIN_FONT_SIZE
          and bf >= UiKit.Layout.MIN_FONT_SIZE and btf >= UiKit.Layout.MIN_FONT_SIZE
          and cf >= UiKit.Layout.MIN_FONT_SIZE)
        for _, action in ipairs({ "shop_back_button", "open_shop_button" }) do
          local seen = {}
          for _, nd in ipairs(f.order) do
            if (nd.kind == "EUITextLabel" or nd.name:match("_price_icon$")) and nd:is_effectively_visible() then
              local bounds = chk_rect(nd, sh, bg_r, seen)
              assert.is_true(bounds.x >= 0 and bounds.y >= 0 and bounds.x + bounds.w <= sw and bounds.y + bounds.h <= sh
                and not nd.TouchEnabled, nd.name)
              if nd.kind == "EUITextLabel" then
                assert.is_true(nd.FontSize >= UiKit.Layout.MIN_FONT_SIZE, nd.name)
              else
                assert.are.equal(bounds.w, bounds.h, nd.name)
              end
              assert_in(bounds, nd.parent:world_rect(), nd.name)
              texts[nd] = true
            end
          end
          assert.is_true(g(action):simulate_click())
        end
        for _, node in ipairs(f.order) do
          if node.kind == "EUITextLabel" or node.name:match("_price_icon$") then
            assert.is_true(texts[node], node.name)
          end
        end
        measured[sw] = { bg_w = bg_r.w, tf = tf, sf = sf, btf = btf }
      end
    end
    assert.is_true(measured[1920].bg_w == 1920 and measured[720].bg_w == 720 and measured[2402].bg_w == 2402
      and measured[720].tf < measured[1920].tf and measured[720].sf < measured[1920].sf
      and measured[720].btf < measured[1920].btf
      and measured[1920].tf == measured[2402].tf and measured[1920].sf == measured[2402].sf)

    local f, p, g = open_panel()
    local init_cnt, bg = f.create_count, g("modal_bg")
    p:Relayout(1920, 1080)
    local before = bg:world_rect()
    for _, bad in ipairs({ { 0, 720 }, { 1280, -1 }, { math.huge, 720 } }) do
      assert.is_false(p:Relayout(bad[1], bad[2]))
    end
    assert.are.same(before, bg:world_rect())
    p:Relayout(720, 1280)
    p:Relayout(2402, 1080)
    assert.is_true(f.create_count == init_cnt and g("modal_bg") == bg)
  end)

  it("复活界面左右对称安全边距并自 modal_top 顶对齐，八档画幅统一生效", function()
    local cases = {
      { 1920, 1080, 144, 204 }, { 1280, 720, 100, 136 }, { 2280, 1080, 168, 204 },
      { 2402, 1080, 180, 204 }, { 720, 1280, 20, 236 }, { 1920, 1440, 144, 268 },
      { 1920, 1199, 144, 224 }, { 1920, 886, 144, 168 },
    }
    for _, c in ipairs(cases) do
      local sw, sh, margin, top = c[1], c[2], c[3], c[4]
      local frame = UiKit.Layout.new_revive_frame()
      assert.is_true(UiKit.Layout.compute_revive_into(sw, sh, frame))
      local tag = sw .. "x" .. sh
      assert.are.equal(top, frame.viewport.modal_top, tag)
      assert.are.equal(top, frame.countdown_card.y, tag)
      for _, rect in ipairs({ frame.countdown_card, frame.shop_title, frame.shop_card, frame.feedback_text }) do
        assert.are.equal(margin, rect.x, tag)
        assert.are.equal(sw - margin, rect.x + rect.w, tag)
      end
      local first, last = frame.mode_rows[1].card, frame.mode_rows[#frame.mode_rows].card
      assert.are.equal(margin, first.x, tag)
      assert.is_true(last.x + last.w <= sw - margin and sw - margin - (last.x + last.w) < UiKit.Tokens.GRID, tag)
      for _, row in ipairs(frame.mode_rows) do
        assert.are.equal(0, row.card.x % UiKit.Tokens.GRID, tag)
        assert.are.equal(0, row.card.w % UiKit.Tokens.GRID, tag)
      end
      assert.are.equal(0, (last.x - (first.x + first.w)) % UiKit.Tokens.GRID, tag)
    end
  end)

  it("经 ArenaView 投影与插值推进传递 shop.unavailable 并驱动商城按钮禁用与恢复", function()
    local av = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    local _, p, g = open_panel()
    for i, sp in ipairs({ { 100, 180, true, false, "下架加速", "不可用" }, { 103, 177, false, true, "恢复上架", "购买" } }) do
      local shop = make_shop()
      shop.SPEED.unavailable = sp[3]
      local lp = make_snap({ gold = 50, shop = shop, rev = { sp[2], { MODES.FREE }, 240, 3, -4 } }).local_player
      assert.is_true(av:receive_message(H.make_snapshot({ seq = i, tick = sp[1], local_player = lp })))
      av:advance(1 / Config.TICK_RATE)
      p:Update(av:view())
      if i == 1 then assert.is_true(g("open_shop_button"):simulate_click()) end
      assert_btn(g("shop_SPEED_button"), sp[4], C.BTN_BLUE, sp[5], sp[6])
      if sp[3] then begin_ok(p, true, UP.SPEED, "req-speed-off", false) end
    end
  end)
end)
