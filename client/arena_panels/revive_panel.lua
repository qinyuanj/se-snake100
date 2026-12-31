-- 复活等待与 ReviveShop 面板：14588 全屏遮罩 + 31003 明亮底板 + 11081 奶白子卡，全部节点在 Init 经注入工厂创建。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")
local Tokens = require("client.arena_panels.ui_tokens")
local Layout = require("client.arena_panels.ui_layout")
local PanelBase = require("client.arena_panels.panel_base")
local ReviveConfig = require("client.arena_panels.revive_config")
local ReviveShop = require("client.arena_panels.revive_shop")

local TICK_RATE = Kernel.Config.TICK_RATE
local MAX_WAIT_TENTHS = math.tointeger(Kernel.Config.REVIVE.WAIT_MAX_S * 10) or 600
local MSG_TYPES = Protocol.MESSAGE_TYPES
local TIME_CARD, PURCHASE_TIMEOUT = Protocol.UPGRADES.REVIVE_TIME_CARD, Protocol.REJECTION_REASONS.PURCHASE_TIMEOUT
local MAX_TRACKED_REQUESTS = Protocol.LIMITS.MAX_TRACKED_REQUESTS

local expect, place_rect = PanelBase.expect, PanelBase.place_rect
local pair_text, set_visible_list = PanelBase.pair_text, PanelBase.set_visible_list

local REQUIRED_METHODS = { "create_container", "create_label", "create_image", "create_button" }
local MODE_ROWS, SHOP_ROWS = ReviveConfig.MODE_ROWS, ReviveConfig.SHOP_ROWS
local EMPTY_TEXT, COUNTDOWN_EFFECT_TEXT = ReviveConfig.STATUS_EMPTY, ReviveConfig.COUNTDOWN_EFFECT_TEXT
local STATUS_PENDING, STATUS_UNAVAILABLE, STATUS_BUY =
  ReviveConfig.STATUS_PENDING, ReviveConfig.STATUS_UNAVAILABLE, ReviveConfig.STATUS_BUY
local STATUS_MAX_LEVEL, STATUS_PURCHASE_OK, STATUS_REVIVE_OK =
  ReviveConfig.STATUS_MAX_LEVEL, ReviveConfig.STATUS_PURCHASE_OK, ReviveConfig.STATUS_REVIVE_OK
local STATUS_PURCHASE_FAILED, STATUS_REVIVE_FAILED = ReviveConfig.STATUS_PURCHASE_FAILED, ReviveConfig.STATUS_REVIVE_FAILED
local PURCHASE_FAIL_TEXT, REVIVE_FAIL_TEXT = ReviveConfig.PURCHASE_FAIL_TEXT, ReviveConfig.REVIVE_FAIL_TEXT
local DEATH_CAUSE_TEXT = ReviveConfig.DEATH_CAUSE_TEXT
local PENDING_HINT_TEXT = ReviveConfig.PENDING_HINT_TEXT

local function price_text(price)
  return PanelBase.number_text(assert(math.tointeger(price)))
end

for _, row in ipairs(SHOP_ROWS) do
  for lv = 0, row.default_max_level do pair_text("l", lv, row.default_max_level, "/") end
end

---@class ClientRevivePanel: ClientPanelRuntime
---@field _m table
---@field _revision SpokeState
---@field _mode_visible SpokeState
local RevivePanel = {}
RevivePanel.__index = RevivePanel
PanelBase.bind_runtime(RevivePanel)

local function set_countdown(b, ticks)
  local rem = (ticks or 0) > 0 and ticks or 0
  b.remaining_ticks, b.countdown_text = rem, PanelBase.ticks_text(rem, TICK_RATE, MAX_WAIT_TENTHS)
end

local function set_loss(view, revive)
  local cause = revive and revive.death_cause
  view.death_cause, view.death_cause_text = cause, DEATH_CAUSE_TEXT[cause] or EMPTY_TEXT
  local score = revive and revive.pre_death_score
  local segments = revive and revive.pre_death_segments
  local held = revive and revive.pre_death_held_skill
  view.score_text = score and PanelBase.number_text(score) or EMPTY_TEXT
  view.segments_text = segments and PanelBase.number_text(segments) or EMPTY_TEXT
  view.skill_text = revive and (PanelBase.skill_name(held) or "无") or EMPTY_TEXT
end

local function sync_summary(panel, compare)
  local m = panel._m
  local out, b, n = compare and m.after_sum or m.before_sum, m.backing, 8
  out[1], out[2], out[3], out[4] = b.visible, b.countdown_text, b.feedback_text, b.death_cause_text
  out[5] = b.shop_source
  out[6], out[7], out[8] = b.score_text, b.segments_text, b.skill_text
  for i = 1, #MODE_ROWS do
    local e = m.modes[MODE_ROWS[i].id]
    out[n + 1], out[n + 2], n = e.enabled, e.status_text, n + 2
  end
  for i = 1, #SHOP_ROWS do
    local e = m.shops[SHOP_ROWS[i].id]
    out[n + 1], out[n + 2], out[n + 3], out[n + 4], n =
      e.price_text, e.level_text, e.status_text, e.enabled, n + 4
  end
  out.count = n
  if not compare then return end
  for i = 1, m.before_sum.count or 0 do
    if m.before_sum[i] ~= out[i] then
      PanelBase.bump(panel._revision)
      return
    end
  end
end

local function refresh_shop_one(m, id)
  local e = m.shops[id]
  local pending, at_max = m.pending_purchases[id] ~= nil, e.at_max_level
  e.pending, e.grayed = pending, at_max
  e.enabled = m.backing.visible and not at_max and not pending and not e.unavailable
  e.status_text = at_max and STATUS_MAX_LEVEL
    or (pending and STATUS_PENDING or (e.enabled and STATUS_BUY or STATUS_UNAVAILABLE))
end

local function refresh_modes(m)
  local vis, pending_revive = m.backing.visible, m.pending_revive ~= nil
  for i = 1, #MODE_ROWS do
    local id = MODE_ROWS[i].id
    local e, allowed = m.modes[id], vis and m.allowed[id] == true
    e.available, e.pending, e.enabled = allowed, pending_revive, allowed and not pending_revive
    e.status_text = pending_revive and STATUS_PENDING or (allowed and EMPTY_TEXT or STATUS_UNAVAILABLE)
  end
end

local function reset_waiting(m, refresh_all_flag)
  m.backing.shop_source = nil
  m.backing.visible, m.backing.total_ticks = false, 0
  set_loss(m.backing, nil)
  set_countdown(m.backing, 0)
  for i = 1, #MODE_ROWS do m.allowed[MODE_ROWS[i].id] = false end
  if refresh_all_flag then
    for i = 1, #SHOP_ROWS do refresh_shop_one(m, SHOP_ROWS[i].id) end
    refresh_modes(m)
  end
end

local function defer_req(m, req)
  m.deferred[#m.deferred + 1] = req
  if #m.deferred > MAX_TRACKED_REQUESTS then table.remove(m.deferred, 1) end
end

local function has_pending(m)
  if m.pending_revive ~= nil then return true end
  for i = 1, #SHOP_ROWS do
    if m.pending_purchases[SHOP_ROWS[i].id] ~= nil then return true end
  end
  return false
end

local function refresh_feedback(m)
  m.backing.feedback_text = has_pending(m) and PENDING_HINT_TEXT or m.terminal_text
end

-- 同一会话的待确认状态跨面板与等待轮次保留；只有会话结束或切换账号才清理。
local function clear_session_pending(m)
  for i = 1, #SHOP_ROWS do m.pending_purchases[SHOP_ROWS[i].id] = nil end
  m.pending_revive = nil
  for i = 1, #m.deferred do m.deferred[i] = nil end
end

---@param factory ClientPanelFactory
---@param options table?
---@return ClientRevivePanel
function RevivePanel.new(factory, options)
  local modes, mode_v, mode_list, allowed, shops, shop_v, shop_list = {}, {}, {}, {}, {}, {}, {}
  for i, r in ipairs(MODE_ROWS) do
    local e = {
      id = r.id, label = r.label, price_text = r.price_text, effect_text = r.effect_text,
      available = false, pending = false, enabled = false, status_text = STATUS_UNAVAILABLE,
    }
    modes[r.id], mode_v[r.id], allowed[r.id] = e, PanelBase.readonly(e), false
    mode_list[i] = mode_v[r.id]
  end
  for i, r in ipairs(SHOP_ROWS) do
    local e = {
      id = r.id, label = r.label, effect_text = r.effect_text, level = 0, max_level = r.default_max_level,
      level_text = pair_text("l", 0, r.default_max_level, "/"), price_gold_beans = r.default_price,
      price_text = price_text(r.default_price), at_max_level = false,
      unavailable = false, pending = false, enabled = false, grayed = false, status_text = STATUS_UNAVAILABLE,
    }
    shops[r.id], shop_v[r.id] = e, PanelBase.readonly(e)
    shop_list[i] = shop_v[r.id]
  end
  local backing = {
    visible = false, session_revive_count = 0, remaining_ticks = 0, total_ticks = 0,
    countdown_text = PanelBase.ticks_text(0, TICK_RATE, MAX_WAIT_TENTHS),
    countdown_effect_text = COUNTDOWN_EFFECT_TEXT, feedback_text = EMPTY_TEXT,
    death_cause = nil, death_cause_text = EMPTY_TEXT,
    score_text = EMPTY_TEXT, segments_text = EMPTY_TEXT, skill_text = EMPTY_TEXT,
    modes = PanelBase.readonly(mode_list), modes_by_id = PanelBase.readonly(mode_v),
    shop = PanelBase.readonly(shop_list), shop_by_id = PanelBase.readonly(shop_v),
  }
  local o = type(options) == "table" and options or nil
  return PanelBase.base(factory, "RevivePanel", REQUIRED_METHODS, {
    _m = {
      backing = backing, modes = modes, allowed = allowed, shops = shops,
      pending_purchases = {}, deferred = {}, episode = 0, waiting = false, req_order = 0, fb_order = 0,
      terminal_text = EMPTY_TEXT, session_account = nil,
      shop_ticks = {}, before_sum = {}, after_sum = {}, vis = {}, waiting_vis = {}, mode_rows = {},
      on_revive = o and o.on_revive or nil, on_purchase = o and o.on_purchase or nil,
      on_shop_close = o and o.on_shop_close or nil,
    },
    _view = PanelBase.readonly(backing), _revision = Spoke.State.new(0), _mode_visible = Spoke.State.new(),
  }, RevivePanel)
end

local project

local function commit(panel)
  PanelBase.bump(panel._revision)
  PanelBase.sync(panel, project)
  return true
end

local function can_click(panel, in_shop)
  local view = panel._view
  return not panel._disposed and panel._mode_visible:now() ~= false and view.visible
    and (view.shop_source ~= nil) == in_shop
end

local function set_shop_source(panel, source)
  local model = panel._m
  model.backing.visible = source ~= nil
  model.backing.shop_source = source
  for _, row in ipairs(SHOP_ROWS) do refresh_shop_one(model, row.id) end
  return commit(panel)
end

function RevivePanel:open_color_shop()
  if self._disposed or not self._m.selecting or self._view.visible then return false end
  return set_shop_source(self, "color")
end

function RevivePanel:open_battle_shop()
  if self._disposed or not self._m.entity_id or self._m.waiting or self._view.visible then return false end
  self._m.terminal_text = EMPTY_TEXT
  refresh_feedback(self._m)
  return set_shop_source(self, "battle")
end

function RevivePanel:close_battle_shop()
  if self._disposed or self._view.shop_source ~= "battle" then return false end
  return set_shop_source(self, nil)
end

---@return ClientRevivePanel
function RevivePanel:Init()
  if not PanelBase.begin_init(self) then return self end
  local m, C, F, Z = self._m, Tokens.COLOR, Tokens.FONT_SIZE, Tokens.Z
  m.layout = Layout.new_revive_frame(self._frame)
  local vis = m.vis

  local function lbl(name, parent, col, bold, sz, align, text, empty_init)
    return PanelBase.create_label(self, name, parent, col, bold, sz, align,
      Z.MODAL_LABEL, text, "slot", vis, empty_init and EMPTY_TEXT or nil)
  end

  local function card(name, parent)
    local opts = PanelBase.card_opts(parent, C.CARD_CREAM, Z.MODAL_CARD, Tokens.STRETCH.SUB_CARD, Tokens.OPACITY.SOLID)
    return PanelBase.create_image(self, name, opts, "slot", vis)
  end

  local function price_icon(name, parent, image)
    return PanelBase.create_image(self, name, {
      parent = parent, image = image, color = C.TINT_WHITE, opacity = Tokens.OPACITY.SOLID,
      touch_enabled = false, z_order = Z.MODAL_LABEL,
    }, "slot", vis)
  end

  local function button(name, parent, nodes, text, gold, callback)
    local btn = PanelBase.create_button(self, name, {
      parent = parent, image = Tokens.ASSET.ROUND_RECT, color = gold and C.BTN_GOLD or C.BTN_BLUE,
      disable_color = C.BTN_DISABLED, text_color = gold and C.BTN_GOLD_TEXT or C.BTN_BLUE_TEXT,
      text = text == nil and STATUS_BUY or nil, font_size = F.SUBTITLE, stretch = Tokens.STRETCH.BUTTON,
      z_order = Z.MODAL_CONTENT, disabled = true,
    }, text, "slot", true, nodes)
    if btn.on_click ~= nil then
      btn:on_click(callback)
    end
    return btn
  end

  local function navigate(in_shop)
    if not can_click(self, in_shop) then return end
    if m.backing.shop_source == "battle" or m.backing.shop_source == "color" then
      set_shop_source(self, nil)
      if m.on_shop_close then m.on_shop_close() end
      return
    end
    m.backing.shop_source = not in_shop and "revive" or nil
    commit(self)
  end

  local function shop_button(name, parent, nodes, product)
    if product == nil then
      return button(name, parent, nodes, ReviveConfig.SHOP_BACK, false, function() navigate(true) end)
    end
    return button(name, parent, nodes, nil, false, function()
      if can_click(self, true) and m.shops[product].enabled and m.on_purchase then m.on_purchase(product) end
    end)
  end

  m.root = PanelBase.create_container(self, "revive_root", { z_order = Z.MODAL_MASK }, "slot", vis)
  m.mask, m.bg = PanelBase.modal_shell(self, "revive", m.root, "slot", vis)
  local bg = m.bg
  m.fb_text = lbl("revive_feedback_text", bg, C.TEXT_DARK, false, F.BODY, "center", nil, true)
  vis = m.waiting_vis
  m.cd_card = card("revive_countdown_card", bg)
  m.cd_cap = lbl("revive_countdown_caption", m.cd_card, C.TEXT_DARK, true, F.TITLE, "left", ReviveConfig.COUNTDOWN_CAPTION)
  m.cd_val = lbl("revive_countdown_value", m.cd_card, C.TEXT_GOLD, true, F.TITLE, "left", nil, true)
  m.cd_cause = lbl("revive_death_cause", m.cd_card, C.TEXT_DANGER, true, F.TITLE, "left", nil, true)
  m.summary = card("revive_summary_card", bg)
  local function stat(key, caption)
    local prefix = "revive_summary_" .. key
    m[key .. "_caption"] = lbl(prefix .. "_caption", m.summary, C.TEXT_SUB, false, F.BODY, "right", caption)
    m[key] = lbl(prefix, m.summary, C.TEXT_DARK, true, F.SUBTITLE, "left", nil, true)
  end
  stat("score", "阵亡前积分：")
  stat("segments", "蛇身节数：")
  stat("skill", "持有技能：")
  m.cd_eff = lbl("revive_countdown_effect", m.summary, C.TEXT_DARK, false, F.BODY, "center", COUNTDOWN_EFFECT_TEXT)
  m.rules = lbl("revive_summary_rules", m.summary, C.TEXT_SUB, false, F.BODY, "center", ReviveConfig.SHARED_RULES)
  m.auto_hint = lbl("revive_auto_hint", bg, C.TEXT_DARK, false, F.BODY, "center", ReviveConfig.AUTO_HINT)
  for i, row in ipairs(MODE_ROWS) do
    local id = row.id
    local p = "revive_mode_" .. id
    local mcard = card(p .. "_card", bg)
    m.mode_rows[i] = {
      card = mcard,
      price_icon = price_icon(p .. "_price_icon", mcard, row.price_icon),
      button = button(p .. "_button", mcard, vis, row.label, true, function()
        if can_click(self, false) and m.modes[id].enabled and m.on_revive then m.on_revive(id) end
      end),
      label = lbl(p .. "_label", mcard, C.TEXT_DARK, true, F.SUBTITLE, "center", row.label),
      price = lbl(p .. "_price", mcard, C.TEXT_GOLD, false, F.SUBTITLE, "left", row.price_text),
      effect = lbl(p .. "_effect", mcard, C.TEXT_DARK, false, F.BODY, "center", row.effect_text),
      status = lbl(p .. "_status", mcard, C.TEXT_SUB, false, F.CAPTION, "center", nil, true),
    }
  end
  m.open_shop = button("revive_open_shop_button", bg, vis, ReviveConfig.SHOP_TITLE, false, function() navigate(false) end)
  m.shop_page = ReviveShop.Init(self, bg, shop_button)
  self._initialized = true
  return self
end

local function layout_nodes(self, sw, sh)
  local m = self._m
  local frame = m.layout
  Layout.compute_revive_into(sw, sh, frame, m.backing.shop_source == "battle")
  place_rect(self, m.root, frame.screen, nil, sh)
  place_rect(self, m.mask, frame.screen)
  place_rect(self, m.bg, frame.battle and frame.battle_box or frame.screen)
  place_rect(self, m.open_shop, frame.navigation, frame.subtitle_font)
  ReviveShop.Relayout(m.shop_page, frame)
  place_rect(self, m.cd_card, frame.countdown_card)
  place_rect(self, m.cd_cap, frame.countdown_caption, frame.title_font)
  place_rect(self, m.cd_val, frame.countdown_value, frame.title_font)
  place_rect(self, m.cd_cause, frame.countdown_cause, frame.title_font)
  local summary = frame.summary
  place_rect(self, m.summary, summary.card)
  place_rect(self, m.score_caption, summary.score_caption, frame.body_font)
  place_rect(self, m.segments_caption, summary.segments_caption, frame.body_font)
  place_rect(self, m.skill_caption, summary.skill_caption, frame.body_font)
  place_rect(self, m.score, summary.score, frame.subtitle_font)
  place_rect(self, m.segments, summary.segments, frame.subtitle_font)
  place_rect(self, m.skill, summary.skill, frame.subtitle_font)
  place_rect(self, m.cd_eff, frame.countdown_effect, frame.body_font)
  place_rect(self, m.rules, summary.rules, frame.body_font)
  place_rect(self, m.auto_hint, summary.auto_hint, frame.body_font)
  for i, row in ipairs(m.mode_rows) do
    local rects = frame.mode_rows[i]
    place_rect(self, row.card, rects.card)
    place_rect(self, row.label, rects.label, frame.subtitle_font)
    place_rect(self, row.price_icon, rects.price_icon)
    place_rect(self, row.price, rects.price, frame.mode_price_font)
    place_rect(self, row.effect, rects.effect, frame.mode_effect_font)
    local mode = assert(MODE_ROWS[i])
    expect(self, row.effect, "set_text", frame.wrap_effect and mode.wrapped_effect or mode.effect_text)
    place_rect(self, row.status, rects.status, frame.caption_font)
    place_rect(self, row.button, rects.button, frame.subtitle_font)
  end
  place_rect(self, m.fb_text, frame.feedback_text, frame.body_font)
end

project = function(panel, width, height, visible)
  local view, m = panel._view, panel._m
  if width == nil then
    width, height = panel._width:now(), panel._height:now()
    visible = panel._mode_visible:now() ~= false and view.visible == true
  end
  local battle = view.shop_source == "battle"
  if m.layout.battle ~= battle then panel._layout_width = nil end
  PanelBase.apply_layout(panel, width, height, layout_nodes)
  local waiting = visible and view.shop_source == nil
  local shopping = visible and view.shop_source ~= nil
  set_visible_list(panel, m.vis, visible)
  expect(panel, m.mask, "set_visible", visible and not battle)
  set_visible_list(panel, m.waiting_vis, waiting)
  ReviveShop.Update(m.shop_page, view, shopping)
  expect(panel, m.open_shop, "set_disabled", not waiting)
  expect(panel, m.cd_cause, "set_text", view.death_cause_text)
  expect(panel, m.score, "set_text", view.score_text)
  expect(panel, m.segments, "set_text", view.segments_text)
  expect(panel, m.skill, "set_text", view.skill_text)
  expect(panel, m.cd_val, "set_text", view.countdown_text)
  local fb = (not view.visible and view.feedback_text ~= STATUS_REVIVE_OK) and EMPTY_TEXT or view.feedback_text
  if battle and (fb == EMPTY_TEXT or fb == PENDING_HINT_TEXT) then
    fb = panel._frame.is_portrait and ReviveConfig.PORTRAIT_HINT or ReviveConfig.BATTLE_HINT
  end
  expect(panel, m.fb_text, "set_text", fb)
  for i, row in ipairs(m.mode_rows) do
    local e = view.modes[i]
    expect(panel, row.status, "set_text", e.status_text)
    if row.button.set_disabled ~= nil then expect(panel, row.button, "set_disabled", not waiting or not e.enabled) end
  end
end

---@param source table?
---@return table
function RevivePanel:Update(source)
  PanelBase.assert_init(self, "RevivePanel")
  if self._disposed then return self._view end
  local m = self._m
  local b = m.backing
  sync_summary(self, false)
  local has_src = type(source) == "table"
  local tick = has_src and (type(source.latest_tick) == "number" and source.latest_tick
    or (type(source.tick) == "number" and source.tick or nil)) or nil
  if tick ~= nil then m.last_tick = tick end
  local lp, was_vis = has_src and source.local_player or nil, b.visible
  m.selecting = PanelBase.can_preorder(lp)
  local previous_entity = m.entity_id
  m.entity_id = type(lp) == "table" and lp.entity_id or nil
  local revive_prot = m.revive_tick ~= nil and (tick == nil or tick <= m.revive_tick)
  if type(lp) ~= "table" then
    if not revive_prot then
      m.revive_tick, b.session_revive_count = nil, 0
      clear_session_pending(m)
      m.session_account, m.terminal_text, m.fb_order = nil, EMPTY_TEXT, 0
      reset_waiting(m, true)
      refresh_feedback(m)
      sync_summary(self, true)
    end
    PanelBase.sync(self, project)
    return self._view
  end
  local lp_account = lp.account_id
  if lp_account ~= nil then
    if m.session_account ~= nil and m.session_account ~= lp_account then
      clear_session_pending(m)
      m.terminal_text, m.fb_order = EMPTY_TEXT, 0
      m.waiting, m.session_rc, m.remaining_tick = false, nil, nil
      reset_waiting(m, true)
    end
    m.session_account = lp_account
  end
  if not revive_prot then
    m.revive_tick = nil
    local revive, rc = lp.revive, lp.session_revive_count
    if type(revive) == "table" then
      set_loss(b, revive)
      if not m.waiting or (rc ~= nil and m.session_rc ~= nil and rc ~= m.session_rc) then
        b.shop_source = nil
        m.episode, m.waiting, m.terminal_text = m.episode + 1, true, EMPTY_TEXT
      end
      b.visible, b.total_ticks = true, revive.total_ticks or 0
      if m.remaining_tick == nil or (tick ~= nil and tick > m.remaining_tick) then
        m.remaining_tick = nil
        set_countdown(b, revive.remaining_ticks or 0)
      end
      local modes = type(revive.available_modes) == "table" and revive.available_modes or nil
      for i = 1, #MODE_ROWS do
        local id, found = MODE_ROWS[i].id, false
        if modes ~= nil then
          for k = 1, #modes do
            if modes[k] == id then
              found = true
              break
            end
          end
        end
        m.allowed[id] = found
      end
    else
      m.waiting, m.remaining_tick = false, nil
      local color_shop = m.selecting and b.shop_source == "color"
      local battle_shop = m.entity_id and m.entity_id == previous_entity and b.shop_source == "battle"
      if not color_shop and not battle_shop then reset_waiting(m, false) end
    end
    m.session_rc, b.session_revive_count = rc, rc or 0
  end

  local shop, upgrades = lp.shop, lp.upgrades
  for i = 1, #SHOP_ROWS do
    local row = SHOP_ROWS[i]
    local id = row.id
    local e, st = m.shops[id], m.shop_ticks[id]
    if st == nil or (tick ~= nil and tick > st) then
      m.shop_ticks[id] = nil
      local item = type(shop) == "table" and shop[id] or nil
      local has = type(item) == "table"
      local lv = has and (item.level or 0) or (type(upgrades) == "table" and (upgrades[id] or 0) or 0)
      local mlv = has and item.max_level or row.default_max_level
      local price = has and item.price_gold_beans or row.default_price
      e.level, e.max_level, e.price_gold_beans = lv, mlv, price
      e.level_text, e.price_text = pair_text("l", lv, mlv, "/"), price_text(price)
      e.at_max_level, e.unavailable = (has and item.at_max_level == true) or lv >= mlv, has and item.unavailable == true
    end
    refresh_shop_one(m, id)
  end
  refresh_modes(m)
  if was_vis and not b.visible then m.terminal_text = EMPTY_TEXT end
  refresh_feedback(m)
  sync_summary(self, true)
  PanelBase.sync(self, project)
  return self._view
end

local function set_terminal_fb(m, req, text)
  if req.order >= m.fb_order then m.fb_order, m.terminal_text = req.order, text end
end

local function begin_action(panel, is_revive, key, rid)
  PanelBase.assert_init(panel, "RevivePanel")
  local m = panel._m
  local ok = not panel._disposed and m.backing.visible and type(rid) == "string" and #rid > 0
  if not ok or (is_revive and m.pending_revive ~= nil) then return false end
  local e = (is_revive and m.modes or m.shops)[key]
  if e == nil or (is_revive and not e.available) or (not is_revive and not e.enabled) then return false end
  m.req_order = m.req_order + 1
  local req = { id = rid, key = key, is_revive = is_revive, episode = m.episode, order = m.req_order }
  if m.backing.shop_source == "battle" then
    req.episode, req.entity_id = m.episode + 1, m.entity_id
  end
  if is_revive then
    m.pending_revive = req
    refresh_modes(m)
  else
    m.pending_purchases[key] = req
    refresh_shop_one(m, key)
  end
  m.fb_order = req.order
  refresh_feedback(m)
  return commit(panel)
end

---@param product string
---@param request_id string
---@return boolean
function RevivePanel:begin_purchase(product, request_id) return begin_action(self, false, product, request_id) end

---@param mode string
---@param request_id string
---@return boolean
function RevivePanel:begin_revive(mode, request_id) return begin_action(self, true, mode, request_id) end

local function take_receipt(panel, receipt, is_revive, key_field)
  PanelBase.assert_init(panel, "RevivePanel")
  if panel._disposed or type(receipt) ~= "table" then return nil, nil end
  local key, rid = receipt[key_field], receipt.request_id
  if key == nil or type(rid) ~= "string" or #rid == 0 then return nil, nil end
  local m, timeout = panel._m, receipt.ok == false and receipt.reason == PURCHASE_TIMEOUT
  if (is_revive and m.modes or m.shops)[key] == nil then return nil, nil end
  local req = m.pending_purchases[key]
  if is_revive then req = m.pending_revive end
  if req ~= nil and req.key == key and req.id == rid then
    if is_revive then
      m.pending_revive = nil
      refresh_modes(m)
    else
      m.pending_purchases[key] = nil
    end
    if timeout then
      req.timed_out = true
      defer_req(m, req)
    end
    return req, key
  end
  for idx = #m.deferred, 1, -1 do
    local item = m.deferred[idx]
    if item.is_revive == is_revive and item.key == key and item.id == rid then
      if timeout then
        if item.timed_out then return nil, nil end
        item.timed_out = true
      else
        table.remove(m.deferred, idx)
      end
      return item, key
    end
  end
  return nil, nil
end

local function failure_text(is_revive, reason)
  return (is_revive and REVIVE_FAIL_TEXT or PURCHASE_FAIL_TEXT)[reason]
    or (is_revive and STATUS_REVIVE_FAILED or STATUS_PURCHASE_FAILED)
end

local function apply_result(panel, receipt, is_revive)
  local req, key = take_receipt(panel, receipt, is_revive, is_revive and "mode" or "product")
  if req == nil or receipt == nil then return false end
  local m = panel._m
  local b, cur_ep, tick = m.backing, m.waiting and req.episode == m.episode, m.last_tick or -1
  if is_revive and not cur_ep then
    if receipt.ok ~= true then set_terminal_fb(m, req, failure_text(true, receipt.reason)) end
    refresh_feedback(m)
    return commit(panel)
  end
  if receipt.ok ~= true then
    set_terminal_fb(m, req, failure_text(is_revive, receipt.reason))
    if is_revive then
      refresh_modes(m)
    else
      refresh_shop_one(m, key)
    end
  elseif is_revive then
    m.revive_tick, m.waiting, m.remaining_tick = tick, false, nil
    set_terminal_fb(m, req, STATUS_REVIVE_OK)
    reset_waiting(m, true)
  else
    local e = m.shops[key]
    if e ~= nil and receipt.level ~= nil and receipt.level > e.level then
      local lv, mlv = receipt.level, receipt.max_level ~= nil and receipt.max_level or e.max_level
      e.level, e.max_level, e.level_text, e.at_max_level, m.shop_ticks[key] = lv, mlv, pair_text("l", lv, mlv, "/"),
        lv >= mlv, tick
    end
    if cur_ep and (not req.entity_id or req.entity_id == m.entity_id)
      and b.visible and key == TIME_CARD and receipt.revive_remaining_ticks ~= nil
      and receipt.revive_remaining_ticks < b.remaining_ticks then
      set_countdown(b, receipt.revive_remaining_ticks)
      m.remaining_tick = tick
      refresh_modes(m)
    end
    set_terminal_fb(m, req, STATUS_PURCHASE_OK)
    refresh_shop_one(m, key)
  end
  refresh_feedback(m)
  return commit(panel)
end

---@param receipt table?
---@return boolean
function RevivePanel:apply_purchase_result(receipt) return apply_result(self, receipt, false) end

---@param receipt table?
---@return boolean
function RevivePanel:apply_revive_result(receipt) return apply_result(self, receipt, true) end

---@param message table?
---@return boolean
function RevivePanel:apply_receipt(message)
  PanelBase.assert_init(self, "RevivePanel")
  if self._disposed or type(message) ~= "table" then return false end
  if message.type == MSG_TYPES.PURCHASE_RESULT then return apply_result(self, message, false) end
  if message.type == MSG_TYPES.REVIVE_RESULT then return apply_result(self, message, true) end
  return false
end

---@param sw number
---@param sh number
---@return boolean
function RevivePanel:Relayout(sw, sh) return PanelBase.relayout(self, sw, sh, nil, "RevivePanel", false) end

---@param visible boolean?
function RevivePanel:set_visible(visible)
  if self._disposed then return end
  self._mode_visible:set(visible)
  if self._initialized then PanelBase.sync(self, project) end
end

---@param builder ClientPanelScope
function RevivePanel:attach_spoke(builder)
  PanelBase.assert_init(self, "RevivePanel", "复活面板")
  PanelBase.effect(self, builder, function(panel, effect)
    effect:d(panel._revision)
    project(panel, effect:d(panel._width), effect:d(panel._height),
      effect:d(panel._mode_visible) ~= false and panel._view.visible == true)
  end)
end

RevivePanel.DEATH_CAUSE_TEXT = DEATH_CAUSE_TEXT

return RevivePanel
