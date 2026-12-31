-- 复活等待与复活商城自测：真实 GM 击杀验证自动免费复活与倒计时递减，手动实例覆盖付费卡与商城组合态、全屏和安全区。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end

local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local UiKit = require("client.arena_panels.api")
local Bootstrap = require("client.gate.api").Bootstrap
local TF = require("client.test.ui.ui_playtest_framework")
local PH = require("client.test.ui.playtest_helpers")

local Config, COLOR, GRID = Kernel.Config, UiKit.Tokens.COLOR, UiKit.Tokens.GRID
local WAIT_TICKS = 120 -- 30Hz 下精确对应 4.0s
local WAIT_TEXT = string.format("%.1fs", WAIT_TICKS / Config.TICK_RATE)
local COIN_MODE, KEEP_MODE = Protocol.REVIVE_MODES.PARADISE_COIN, Protocol.REVIVE_MODES.KEEP_REVIVE
local COIN_IMAGE = "official://image/15056"
local BEAN_IMAGE = "official://image/15055"
local MODE_DEFS = {
  { id = COIN_MODE, label = "乐园币复活", effect = "立即复活，重置本局成长与持有技能" },
  { id = KEEP_MODE, label = "保级复活", effect = "立即复活，保留本局成长与持有技能" },
}
local SHOP_SPECS = {
  { key = "SNAKE_BODY", effect = "出生蛇身 +1 节", label = "已满级", touch = false },
  { key = "SIZE", effect = "体型间距 +10%", label = "购买", touch = true },
  { key = "SPEED", effect = "出生速度 +10%", label = "不可用", touch = false },
  { key = "MAGNET", effect = "吸收半径 +0.5m", label = "待确认", touch = false },
  { key = "REVIVE_TIME_CARD", effect = "复活等待 -5s", label = "已满级", touch = false },
}
local CD_EFFECT = "免费复活：重置本局成长与持有技能"
local SHOP_OK = { ["购买"] = true, ["已满级"] = true, ["待确认"] = true, ["不可用"] = true }
local SAFE_CHILDREN = {
  "revive_countdown_card", "revive_summary_card", "revive_open_shop_button",
  "revive_mode_paradise_coin_card", "revive_mode_keep_revive_card", "revive_feedback_text",
}
local FULL_WIDTH_CHILDREN = {
  "revive_countdown_card", "revive_summary_card", "revive_feedback_text",
}
local REMOVED_NAMES = {
  "revive_mode_free_card", "revive_mode_free_button", "revive_penalty_card", "revive_penalty_text",
}

---@type ClientRevivePanel
local manual_panel
local manual_nodes = {}

local node = PH.node

local function make_fixture(tick, rem, modes)
  local shop = {}
  for _, it in ipairs(SHOP_SPECS) do
    local s = Config.PERMANENT_UPGRADES[it.key]
    local at_max = it.key == "SNAKE_BODY" or it.key == "REVIVE_TIME_CARD"
    shop[it.key] = {
      level = at_max and s.MAX_LEVELS or 0, max_level = s.MAX_LEVELS,
      price_gold_beans = s.PRICE_GOLD_BEANS, at_max_level = at_max, unavailable = it.key == "SPEED",
    }
  end
  return { tick = tick, local_player = {
    entity_id = 7, account_id = "playtest_local", session_revive_count = 99, shop = shop,
    revive = { remaining_ticks = rem, total_ticks = 600, available_modes = modes,
      death_cause = Protocol.DEATH_CAUSES.DISGUISE_MINE, pre_death_score = 1280,
      pre_death_segments = 128, pre_death_held_skill = "DisguiseMine" },
  } }
end

local function assert_revive_fonts(r, lk, tag, f)
  local tall = f.is_portrait and f.height >= UiKit.Layout.REFERENCE_HEIGHT * 2 and f.scale >= 1
  local cases = {
    { "revive_countdown_caption", UiKit.Tokens.FONT_SIZE.TITLE },
    { "revive_countdown_value", UiKit.Tokens.FONT_SIZE.TITLE },
    { "revive_shop_title", UiKit.Tokens.FONT_SIZE.TITLE },
    { "revive_shop_SNAKE_BODY_name", UiKit.Tokens.FONT_SIZE.SUBTITLE },
    { "revive_shop_SNAKE_BODY_price", UiKit.Tokens.FONT_SIZE.SUBTITLE },
    { "revive_shop_SNAKE_BODY_level", UiKit.Tokens.FONT_SIZE.SUBTITLE },
    { "revive_mode_paradise_coin_label", UiKit.Tokens.FONT_SIZE.SUBTITLE },
    { "revive_mode_paradise_coin_price", tall and UiKit.Tokens.FONT_SIZE.TITLE * 2 or UiKit.Tokens.FONT_SIZE.SUBTITLE },
    { "revive_countdown_effect", UiKit.Tokens.FONT_SIZE.BODY },
    { "revive_shop_SNAKE_BODY_status", UiKit.Tokens.FONT_SIZE.BODY },
    { "revive_mode_keep_revive_effect", tall and UiKit.Tokens.FONT_SIZE.HEADING * 2 or UiKit.Tokens.FONT_SIZE.BODY },
    { "revive_feedback_text", UiKit.Tokens.FONT_SIZE.BODY },
    { "revive_shop_SNAKE_BODY_button_text", UiKit.Tokens.FONT_SIZE.SUBTITLE },
    { "revive_mode_keep_revive_button_text", UiKit.Tokens.FONT_SIZE.SUBTITLE },
    { "revive_death_cause", UiKit.Tokens.FONT_SIZE.TITLE },
    { "revive_mode_paradise_coin_status", UiKit.Tokens.FONT_SIZE.CAPTION },
  }
  for _, case in ipairs(cases) do
    local name, base = case[1], case[2]
    local expected = UiKit.LayoutUtil.scaled_font(base, f.scale, UiKit.Layout.MIN_FONT_SIZE)
    local n = node(lk, name)
    r:assert(tag .. "_" .. name .. "_font", n ~= nil and n.FontSize == expected,
      "expected=" .. tostring(expected) .. " actual=" .. tostring(n and n.FontSize))
  end
end

-- 底板铺满全屏；安全区约束落在内容区各直接子卡与底部反馈上，复活内容左右边距对称并自 modal_top 顶对齐。
local function assert_fullscreen_safe(r, lk, tag)
  local rs, bg = assert(TF.rootNode, "no rootNode").Size, node(lk, "revive_modal_bg")
  r:assertVisible(tag .. "_bg_visible", bg)
  if bg ~= nil then
    r:assert(tag .. "_bg_fullscreen", math.abs(bg.Position.x) <= 1 and math.abs(bg.Position.y) <= 1
      and math.abs(bg.Size.x - rs.x) <= 1 and math.abs(bg.Size.y - rs.y) <= 1)
  end
  for _, name in ipairs(SAFE_CHILDREN) do
    local n = node(lk, name)
    r:assertVisible(tag .. "_" .. name .. "_visible", n)
    if n ~= nil then PH.assert_modal_safe_area(r, n, tag .. "_" .. name) end
  end
  local f = UiKit.Layout.new_frame()
  r:assert(tag .. "_layout_computed", UiKit.Layout.compute_into(rs.x, rs.y, f) == true)
  for _, name in ipairs(FULL_WIDTH_CHILDREN) do
    local n = node(lk, name)
    if n ~= nil then
      local left, right = n.Position.x, rs.x - (n.Position.x + n.Size.x)
      r:assert(tag .. "_" .. name .. "_symmetric_margin", math.abs(left - right) <= 1,
        "left=" .. tostring(left) .. " right=" .. tostring(right))
    end
  end
  local countdown = node(lk, "revive_countdown_card")
  if countdown ~= nil then
    local top = rs.y - (countdown.Position.y + countdown.Size.y)
    r:assert(tag .. "_countdown_top_aligned", math.abs(top - f.modal_top) <= 1,
      "top=" .. tostring(top) .. " modal_top=" .. tostring(f.modal_top))
  end
  local left_card = node(lk, "revive_mode_" .. MODE_DEFS[1].id .. "_card")
  local right_card = node(lk, "revive_mode_" .. MODE_DEFS[2].id .. "_card")
  if left_card ~= nil and right_card ~= nil and countdown ~= nil then
    -- 对齐 ui_contract_guard：两张方式卡贴内容左右缘，卡片宽与间距受 4px 栅格约束，右侧仅保留栅格余量。
    local content_left, content_right = countdown.Position.x, countdown.Position.x + countdown.Size.x
    local left_gap = left_card.Position.x - content_left
    local right_gap = content_right - (right_card.Position.x + right_card.Size.x)
    local gap = right_card.Position.x - (left_card.Position.x + left_card.Size.x)
    r:assert(tag .. "_mode_cards_left_aligned", math.abs(left_gap) <= 1,
      "left_gap=" .. tostring(left_gap))
    r:assert(tag .. "_mode_cards_right_grid_residue", right_gap >= -1 and right_gap < GRID,
      "right_gap=" .. tostring(right_gap))
    r:assert(tag .. "_mode_cards_grid_aligned",
      left_card.Position.x % GRID == 0 and left_card.Size.x % GRID == 0
        and right_card.Position.x % GRID == 0 and right_card.Size.x % GRID == 0 and gap % GRID == 0,
      "left=" .. tostring(left_card.Position.x) .. " w=" .. tostring(left_card.Size.x)
        .. " right=" .. tostring(right_card.Position.x) .. " gap=" .. tostring(gap))
  end
  assert_revive_fonts(r, lk, tag, f)
  local function assert_above(upper_name, lower_name)
    local upper, lower = node(lk, upper_name), node(lk, lower_name)
    r:assert(tag .. "_" .. upper_name .. "_above_" .. lower_name,
      upper ~= nil and lower ~= nil and upper.Position.y > lower.Position.y + lower.Size.y,
      upper_name .. " 须在 " .. lower_name .. " 上方")
  end
  assert_above("revive_countdown_card", "revive_summary_card")
  for _, def in ipairs(MODE_DEFS) do
    local card = "revive_mode_" .. def.id .. "_card"
    assert_above("revive_summary_card", card)
    assert_above(card, "revive_open_shop_button")
  end
end

local function assert_price(r, lk, prefix, image, amount)
  local icon, price = node(lk, prefix .. "_price_icon"), node(lk, prefix .. "_price")
  r:assertVisible(prefix .. "_price_icon_visible", icon)
  r:assertVisible(prefix .. "_price_visible", price)
  if icon == nil or price == nil then return end
  r:assertEqual(prefix .. "_currency", icon.Image, image)
  r:assert(prefix .. "_icon_color", PH.color_near(icon.Color, COLOR.TINT_WHITE, 2))
  local expected = string.format("%d", amount)
  r:assertText(prefix .. "_amount", price, expected)
  PH.assert_text_fits(r, price)
  r:assert(prefix .. "_price_size",
    icon.Size.x == icon.Size.y and icon.Size.x >= price.FontSize
      and price.Size.y >= price.FontSize,
    "icon=" .. tostring(icon.Size) .. " price=" .. tostring(price.Size))
  r:assert(prefix .. "_price_aligned",
    icon.Position.x + icon.Size.x < price.Position.x
      and math.abs(icon.Position.y + icon.Size.y / 2 - price.Position.y - price.Size.y / 2) <= 1,
    "icon=" .. tostring(icon.Position) .. " price=" .. tostring(price.Position))
end

local function assert_mode_prices(r, lk)
  assert_price(r, lk, "revive_mode_paradise_coin", COIN_IMAGE, Config.REVIVE.PARADISE_COIN_REVIVE_PRICE)
  assert_price(r, lk, "revive_mode_keep_revive", BEAN_IMAGE, Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS)
end

local function assert_shop_prices(r, lk, shop)
  for _, it in ipairs(SHOP_SPECS) do
    local item = shop and shop[it.key]
    local price = item and item.price_gold_beans or Config.PERMANENT_UPGRADES[it.key].PRICE_GOLD_BEANS
    assert_price(r, lk, "revive_shop_" .. it.key, BEAN_IMAGE, price)
  end
end

local function assert_removed(r, tag, ns)
  for _, name in ipairs(REMOVED_NAMES) do
    r:assert(tag .. "_absent_" .. name, TF.findNode(name) == nil and (ns == nil or ns[name] == nil))
  end
end

local function assert_btn(r, p, btn, touch, col)
  r:assertTouchEnabled(p .. "_touch", btn, touch)
  local c = btn ~= nil and btn.Color or nil
  r:assert(p .. "_btn_color_match", c ~= nil and PH.color_near(c, col, 2))
end

local function assert_mode(r, lk, def, exp_st, exp_t)
  local p = "revive_mode_" .. def.id
  PH.assert_visible_all(r, lk and "m" or "l", lk,
    PH.prefixed(p, { "card", "label", "price_icon", "price", "effect", "status", "button", "button_text" }))
  local pr, st, btn = node(lk, p .. "_price"), node(lk, p .. "_status"), node(lk, p .. "_button")
  local lb, ef, bt = node(lk, p .. "_label"), node(lk, p .. "_effect"), node(lk, p .. "_button_text")
  r:assert(p .. "_texts", lb.Text == def.label and ef.Text:gsub("\n", "") == def.effect and bt.Text == def.label
    and pr ~= nil and type(pr.Text) == "string" and #pr.Text > 0)
  PH.assert_text_fits(r, ef)
  PH.assert_text_fits(r, bt)
  PH.log_node_geom(p .. "_button", btn)
  r:assert(p .. "_height", btn.Size.y >= 64 * math.min(1, assert(TF.rootNode).Size.y / 1080))
  if st == nil or btn == nil then return end
  r:assertEqual(p .. "_status_text", st.Text, exp_st)
  assert_btn(r, p, btn, exp_t, exp_t and COLOR.BTN_GOLD or COLOR.BTN_DISABLED)
end

local function assert_shop(r, lk, it, is_m)
  local p = "revive_shop_" .. it.key
  PH.assert_visible_all(r, is_m and "m" or "l", lk,
    PH.prefixed(p, { "name", "price_icon", "price", "level", "status", "button", "button_text" }))
  local lv, st, btn, lbl = node(lk, p .. "_level"), node(lk, p .. "_status"),
    node(lk, p .. "_button"), node(lk, p .. "_button_text")
  PH.assert_font_min(r, p .. "_nf", node(lk, p .. "_name"), 12)
  PH.assert_font_min(r, p .. "_bf", lbl, 12)
  PH.assert_text_fits(r, lv)
  PH.assert_text_fits(r, st)
  PH.assert_text_fits(r, lbl)
  if lv == nil or st == nil or btn == nil or lbl == nil then return end
  local touch = lbl.Text == "购买"
  if is_m then touch = it.touch end
  local max_99 = it.key == "SNAKE_BODY" or it.key == "REVIVE_TIME_CARD"
  local lv_ok = type(lv.Text) == "string" and lv.Text:match("^%d+/%d+$") ~= nil
    and (not max_99 or lv.Text:match("/99$") ~= nil)
  r:assert(p .. "_level_text", lv_ok, tostring(lv.Text))
  r:assert(p .. "_state", st.Text == it.effect and ((is_m and lbl.Text == it.label) or (not is_m and SHOP_OK[lbl.Text] == true)))
  assert_btn(r, p, btn, touch, touch and COLOR.BTN_BLUE or COLOR.BTN_DISABLED)
end

local function live_revive_waiting_ready(shared)
  local view = Bootstrap.view()
  local player = type(view) == "table" and view.local_player or nil
  local rev = type(player) == "table" and player.revive or nil
  local val = TF.findNode("revive_countdown_value")
  local sec = val ~= nil and PH.parse_seconds(val.Text) or nil
  if type(rev) ~= "table" or sec == nil or sec <= 0
    or not PH.node_visible("revive_root") or not PH.node_visible("revive_summary_card") then
    return false, "waiting revive not ready"
  end
  shared.cd1, shared.rem1 = sec, tonumber(rev.remaining_ticks)
  return true
end

-- 轮询到仍处于复活等待且倒计时与快照剩余 tick 同时下降，确保 1s 最短等待也能真实采样到递减。
local function live_revive_countdown_decreasing(shared)
  local view = Bootstrap.view()
  local player = type(view) == "table" and view.local_player or nil
  local rev = type(player) == "table" and player.revive or nil
  local val = TF.findNode("revive_shop_countdown_value")
  local sec = val ~= nil and PH.parse_seconds(val.Text) or nil
  local rem = type(rev) == "table" and tonumber(rev.remaining_ticks) or nil
  if type(rev) ~= "table" or not PH.node_visible("revive_shop_countdown_value") or sec == nil or rem == nil
    or type(shared.cd1) ~= "number" or type(shared.rem1) ~= "number"
    or sec >= shared.cd1 or rem >= shared.rem1 then
    return false, "first=" .. tostring(shared.cd1) .. " current=" .. tostring(sec)
      .. " rem=" .. tostring(shared.rem1) .. "->" .. tostring(rem)
  end
  shared.cd2, shared.rem2 = sec, rem
  return true
end

local function wait_visible(name, target)
  return { kind = "wait", name = name, timeout_s = 1, interval_s = 0.03,
    pred = function() return PH.node_visible(target) end }
end

local steps = PH.enter_arena_steps(0.6, 1.2, { check_nodes = { "hud_card_bg" } }, {
  TF.scene("通过 GM 触发真实阵亡并验证实时复活面板"),
  { name = "grant_mine", fn = function(r)
    r:assert("grant_sent", Bootstrap.send_gm({ action = "skill.grant", skill = "DisguiseMine" }))
  end },
  PH.click_step("open_gm", "gm_toggle", 0.3),
  PH.click_step("open_quick_tab", "gm_tab_quick", 0.3),
  PH.click_step("click_kill", "gm_quick_kill", 0.2),

  { kind = "wait", name = "wait_live_revive_waiting", pred = live_revive_waiting_ready,
    timeout_s = 5, interval_s = 0.05 },

  { name = "check_revive_panel_and_items", delay = 0, fn = function(r)
    PH.assert_visible_all(r, "live", nil, {
      "revive_root", "revive_modal_bg", "revive_summary_card", "revive_open_shop_button",
      "revive_countdown_caption", "revive_countdown_value", "revive_countdown_effect",
    })
    assert_fullscreen_safe(r, nil, "live")
    local val, view = TF.findNode("revive_countdown_value"), Bootstrap.view()
    r:assertText("live_cd_effect", TF.findNode("revive_countdown_effect"), CD_EFFECT)
    PH.assert_font_min(r, "revive_countdown_value", val, 12)
    assert_removed(r, "live", nil)
    local lp = type(view) == "table" and view.local_player or nil
    assert_mode_prices(r, nil)
    local rev = type(lp) == "table" and lp.revive or nil
    r:assertNotNil("live_snapshot_revive_present", rev)
    r:assert("waiting_blocks_controls", not PH.node_visible("skill_cast_button")
      and not PH.node_visible("revive_shop_card") and PH.core_gui_enabled("Joystick") == false)
    r:assert("cause", rev.death_cause ~= nil and PH.text_has("revive_death_cause", "阵亡原因"))
    r:assertEqual("held_when_dead", rev.pre_death_held_skill, "DisguiseMine")
    r:assertText("lost_skill", TF.findNode("revive_summary_skill"), "伪装地雷")
    r:assertText("lost_score", TF.findNode("revive_summary_score"), tostring(rev.pre_death_score))
    r:assertText("lost_segments", TF.findNode("revive_summary_segments"), tostring(rev.pre_death_segments))
    r:assertText("rules", TF.findNode("revive_summary_rules"), "所有复活均保留永久强化，清除临时 Buff")
    for _, key in ipairs({ "death_cause", "summary_rules", "summary_skill", "auto_hint" }) do
      PH.assert_text_fits(r, TF.findNode("revive_" .. key))
    end
    r:assert("live_snapshot_remaining_ticks_positive",
      type(rev) == "table" and type(rev.remaining_ticks) == "number" and rev.remaining_ticks > 0,
      "remaining_ticks=" .. tostring(rev and rev.remaining_ticks))
    r:assert("live_snapshot_remaining_within_total",
      type(rev) == "table" and type(rev.total_ticks) == "number" and rev.total_ticks > 0
        and rev.remaining_ticks <= rev.total_ticks,
      "remaining_ticks=" .. tostring(rev and rev.remaining_ticks)
        .. " total_ticks=" .. tostring(rev and rev.total_ticks))
    local sec = val ~= nil and PH.parse_seconds(val.Text) or nil
    r:assertNotNil("live_countdown_seconds_parsed", sec)
    r:assert("live_countdown_first_positive", type(r.shared.cd1) == "number" and r.shared.cd1 > 0,
      "first=" .. tostring(r.shared.cd1) .. " text=" .. tostring(val and val.Text))
  end },

  { name = "check_live_revive_modes", delay = 0, fn = function(r)
    local view = Bootstrap.view()
    local player = type(view) == "table" and view.local_player or nil
    local modes = type(player) == "table" and type(player.revive) == "table"
      and player.revive.available_modes or nil
    r:assert("live_available_modes_present", type(modes) == "table")
    if type(modes) ~= "table" then return end
    -- 本轮真实阵亡后未发起付费请求，付费复活组待确认及双卡禁用由手动实例覆盖。
    for _, def in ipairs(MODE_DEFS) do
      local is_ready = false
      for _, mode in ipairs(modes) do
        if mode == def.id then
          is_ready = true
          break
        end
      end
      assert_mode(r, nil, def, is_ready and "" or "不可用", is_ready)
    end
  end },

  PH.click_step("open_shop", "revive_open_shop_button", 0),
  wait_visible("shop_present", "revive_shop_card"),
  { name = "check_live_revive_shop", delay = 0, fn = function(r)
    r:assertHidden("waiting_hidden", TF.findNode("revive_summary_card"))
    r:assertVisible("revive_shop_title_visible", TF.findNode("revive_shop_title"))
    r:assertVisible("revive_shop_card_visible", TF.findNode("revive_shop_card"))
    local view = Bootstrap.view()
    local player = type(view) == "table" and view.local_player or nil
    assert(type(player) == "table" and type(player.shop) == "table", "缺少权威商城报价")
    assert_shop_prices(r, nil, player.shop)
    for _, it in ipairs(SHOP_SPECS) do assert_shop(r, nil, it, false) end
  end },

  { kind = "wait", name = "wait_live_countdown_decreased", pred = live_revive_countdown_decreasing,
    timeout_s = 2, interval_s = 0.05 },

  PH.click_step("back_to_waiting", "revive_shop_back_button", 0),
  wait_visible("waiting_present", "revive_summary_card"),
  { name = "check_live_countdown_decreased", delay = 0, fn = function(r)
    r:assert("back_to_decision", PH.node_visible("revive_summary_card") and not PH.node_visible("revive_shop_card"))
    TF.safeClick(r, "revive_open_shop_button")
    r:assertNotNil("live_countdown_second_sample", r.shared.cd2)
    r:assert("live_countdown_strictly_decreased",
      type(r.shared.cd1) == "number" and r.shared.cd1 > 0
        and type(r.shared.cd2) == "number" and r.shared.cd2 < r.shared.cd1,
      "first=" .. tostring(r.shared.cd1) .. " second=" .. tostring(r.shared.cd2))
    r:assert("live_snapshot_remaining_strictly_decreased",
      type(r.shared.rem1) == "number" and type(r.shared.rem2) == "number" and r.shared.rem2 < r.shared.rem1,
      "rem1=" .. tostring(r.shared.rem1) .. " rem2=" .. tostring(r.shared.rem2))
  end },

  wait_visible("reopened_before_return", "revive_shop_countdown_value"),
  { kind = "wait", name = "free_return_from_shop", interval_s = 0.2, timeout_s = 62, pred = function()
    return PH.find_local_snake() ~= nil and not PH.node_visible("revive_root") and PH.node_visible("hud_card_bg")
      and PH.core_gui_enabled("Joystick") == true
  end },
  TF.scene("手动实例覆盖付费卡、商城组合态、按钮配色与全屏安全区"),
  { name = "create_manual_revive_panel", delay = 0.4, fn = function(r)
    local panel, m = PH.open_manual_panel(r, Bootstrap.create_revive_panel, "manual_revive")
    manual_panel, manual_nodes = panel, m
    local mask_z = node(m, "revive_modal_mask").LocalZOrder
    local bg_z = node(m, "revive_modal_bg").LocalZOrder
    local shop_z = node(m, "revive_shop_card").LocalZOrder
    r:assert("manual_default_z_order_monotonic", mask_z < bg_z and bg_z < shop_z,
      "mask=" .. tostring(mask_z) .. " bg=" .. tostring(bg_z) .. " shop=" .. tostring(shop_z))
    for _, n in pairs(manual_nodes) do
      if type(n.LocalZOrder) == "number" then n.LocalZOrder = n.LocalZOrder + 1000 end
    end
    manual_panel:set_visible(true)
    manual_panel:Update(make_fixture(1000, WAIT_TICKS, {
      Protocol.REVIVE_MODES.FREE, COIN_MODE, KEEP_MODE,
    }))
  end },

  { name = "check_manual_countdown_paid_modes", delay = 0.3, fn = function(r)
    local value = node(manual_nodes, "revive_countdown_value")
    r:assertVisible("manual_countdown_value_visible", value)
    r:assertText("manual_countdown_exact_4s", value, WAIT_TEXT)
    r:assertText("manual_countdown_effect", node(manual_nodes, "revive_countdown_effect"), CD_EFFECT)
    assert_removed(r, "manual_initial", manual_nodes)
    assert_mode(r, manual_nodes, MODE_DEFS[1], "", true)
    assert_mode(r, manual_nodes, MODE_DEFS[2], "", true)
  end },

  { name = "check_manual_pending_revive", delay = 0.2, fn = function(r)
    local request_id = "revive-playtest-keep"
    r:assert("manual_keep_started", manual_panel:begin_revive(KEEP_MODE, request_id), "保级复活请求被拒绝")
    assert_mode(r, manual_nodes, MODE_DEFS[2], "待确认", false)
    assert_mode(r, manual_nodes, MODE_DEFS[1], "待确认", false)
    r:assertText("manual_pending_feedback", node(manual_nodes, "revive_feedback_text"),
      "已拉起支付面板，未付款稍候自动恢复，不影响购买其他商品")
    r:assert("manual_keep_rejected", manual_panel:apply_revive_result({
      mode = KEEP_MODE, request_id = request_id, ok = false, reason = Protocol.REJECTION_REASONS.INSUFFICIENT_FUNDS,
    }), "保级复活失败回执未生效")
    assert_mode(r, manual_nodes, MODE_DEFS[2], "", true)
    assert_mode(r, manual_nodes, MODE_DEFS[1], "", true)
  end },

  { name = "check_manual_zero_countdown_paid_modes", delay = 0.2, fn = function(r)
    manual_panel:Update({ tick = 1005, local_player = { entity_id = 7 } })
    for name, item in pairs(manual_nodes) do
      if name:match("^revive_.*_price_icon$") then r:assertHidden(name .. "_closed", item) end
    end
    manual_panel:Update(make_fixture(1010, 0, {
      Protocol.REVIVE_MODES.FREE, COIN_MODE, KEEP_MODE,
    }))
    r:assertText("manual_zero_countdown_text", node(manual_nodes, "revive_countdown_value"), "0.0s")
    assert_removed(r, "manual_zero", manual_nodes)
    assert_mode(r, manual_nodes, MODE_DEFS[1], "", true)
    assert_mode(r, manual_nodes, MODE_DEFS[2], "", true)
  end },

  { name = "prepare_manual_final_states", delay = 0.2, fn = function(r)
    manual_panel:Update(make_fixture(1020, WAIT_TICKS, {
      Protocol.REVIVE_MODES.FREE, COIN_MODE,
    }))
    r:assert("manual_enter_shop", TF.dispatchClick(node(manual_nodes, "revive_open_shop_button")))
    r:assert("manual_pending_purchase_started",
      manual_panel:begin_purchase(Protocol.UPGRADES.MAGNET, "revive-playtest-pending-1") == true,
      "begin_purchase rejected")
  end },

  { name = "check_manual_final_states_and_safe_area", delay = 0.4, fn = function(r)
    r:assertText("manual_final_countdown_exact_4s", node(manual_nodes, "revive_shop_countdown_value"), WAIT_TEXT)
    assert_removed(r, "manual_final", manual_nodes)
    for _, it in ipairs(SHOP_SPECS) do assert_shop(r, manual_nodes, it, true) end
    local root_c = node(manual_nodes, "revive_root")
    local bg = node(manual_nodes, "revive_modal_bg")
    local shop_c = node(manual_nodes, "revive_shop_card")
    r:assertVisible("manual_root_visible", root_c)
    PH.assert_modal_safe_area(r, shop_c, "manual_shop")
    assert_shop_prices(r, manual_nodes)
    r:assert("manual_back", TF.dispatchClick(node(manual_nodes, "revive_shop_back_button")))
    assert_mode(r, manual_nodes, MODE_DEFS[1], "", true)
    assert_mode(r, manual_nodes, MODE_DEFS[2], "不可用", false)
    assert_fullscreen_safe(r, manual_nodes, "manual")
    assert_mode_prices(r, manual_nodes)
    PH.assert_text_fits(r, manual_nodes.revive_death_cause)
    PH.assert_inside(r, root_c, nil, "manual_revive_root_screen")
    PH.assert_inside(r, bg, root_c, "manual_revive_modal")
    PH.assert_box(r, bg, "revive_countdown_card", manual_nodes,
      { "revive_countdown_caption", "revive_countdown_value", "revive_death_cause" })
    PH.assert_box(r, bg, "revive_summary_card", manual_nodes,
      { "revive_summary_score", "revive_summary_segments", "revive_summary_skill", "revive_countdown_effect", "revive_summary_rules" })
    for _, def in ipairs(MODE_DEFS) do
      local p = "revive_mode_" .. def.id
      PH.assert_box(r, bg, p .. "_card", manual_nodes,
        PH.prefixed(p, { "label", "price_icon", "price", "effect", "status", "button" }))
    end
    PH.assert_inside(r, shop_c, bg, "revive_shop_card")
    for _, it in ipairs(SHOP_SPECS) do
      PH.assert_inside_all(r, shop_c, manual_nodes, "",
        PH.prefixed("revive_shop_" .. it.key, { "name", "price_icon", "price", "level", "status", "button" }))
    end
  end },
  TF.screenshotStep("revive_waiting"),
})

TF.runAsync(TF.createRunner("revive_panel"), steps, { default_delay = 0, safety_timeout_s = 80 })
