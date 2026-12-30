-- 复活等待与 ReviveShop 面板：14588 全屏遮罩 + 31003 明亮底板 + 11081 奶白子卡，全部节点在 Init 经注入工厂创建。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")
local Tokens = require("client.arena_panels.ui_tokens")
local Layout = require("client.arena_panels.ui_layout")
local PanelBase = require("client.arena_panels.panel_base")
local ReviveConfig = require("client.arena_panels.revive_config")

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

local function sync_summary(panel, compare)
  local m = panel._m
  local out, b, n = compare and m.after_sum or m.before_sum, m.backing, 5
  out[1], out[2], out[3], out[4] = b.visible, b.countdown_text, b.feedback_text, b.death_cause_text
  out[5] = b.shop_source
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
    modes = PanelBase.readonly(mode_list), modes_by_id = PanelBase.readonly(mode_v),
    shop = PanelBase.readonly(shop_list), shop_by_id = PanelBase.readonly(shop_v),
  }
  local o = type(options) == "table" and options or nil
  return PanelBase.base(factory, "RevivePanel", REQUIRED_METHODS, {
    _m = {
      backing = backing, modes = modes, allowed = allowed, shops = shops,
      pending_purchases = {}, deferred = {}, episode = 0, waiting = false, req_order = 0, fb_order = 0,
      terminal_text = EMPTY_TEXT, session_account = nil,
      shop_ticks = {}, before_sum = {}, after_sum = {}, vis = {}, waiting_vis = {}, shop_vis = {},
      mode_rows = {}, shop_rows = {},
      on_revive = o and o.on_revive or nil, on_purchase = o and o.on_purchase or nil,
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

  local function button(name, parent, color, tc, init_t, opt_t)
    return PanelBase.create_button(self, name, {
      parent = parent, image = Tokens.ASSET.ROUND_RECT, color = color, disable_color = C.BTN_DISABLED,
      text_color = tc, text = opt_t, font_size = F.SUBTITLE, stretch = Tokens.STRETCH.BUTTON,
      z_order = Z.MODAL_CONTENT, disabled = true,
    }, init_t, "slot", true, vis)
  end

  local function mk_btn(name, parent, color, tc, init_t, opt_t, map_key, id, cb_key)
    local btn = button(name, parent, color, tc, init_t, opt_t)
    local in_shop = vis == m.shop_vis
    if btn.on_click ~= nil then
      btn:on_click(function()
        local e, cb = self._view[map_key][id], m[cb_key]
        if can_click(self, in_shop) and e ~= nil and e.enabled and cb ~= nil then
          cb(id)
        end
      end)
    end
    return btn
  end

  local function navigation(name, text, in_shop)
    local btn = button(name, m.bg, C.BTN_BLUE, C.BTN_BLUE_TEXT, text)
    if btn.on_click ~= nil then
      btn:on_click(function()
        if not can_click(self, in_shop) then return end
        m.backing.shop_source = not in_shop and "revive" or nil
        commit(self)
      end)
    end
    return btn
  end

  m.root = PanelBase.create_container(self, "revive_root", { z_order = Z.MODAL_MASK }, "slot", vis)
  m.mask, m.bg = PanelBase.modal_shell(self, "revive", m.root, "slot", vis)
  local bg = m.bg
  m.fb_text = lbl("revive_feedback_text", bg, C.TEXT_DARK, false, F.BODY, "center", nil, true)
  vis = m.waiting_vis
  m.cd_card = card("revive_countdown_card", bg)
  m.cd_cap = lbl("revive_countdown_caption", m.cd_card, C.TEXT_DARK, true, F.TITLE, "left", ReviveConfig.COUNTDOWN_CAPTION)
  m.cd_val = lbl("revive_countdown_value", m.cd_card, C.TEXT_GOLD, true, F.TITLE, "left", nil, true)
  m.cd_cause = PanelBase.create_label(self, "revive_death_cause", m.cd_card, C.TEXT_DANGER, true, F.CAPTION, "right",
    Z.MODAL_LABEL, EMPTY_TEXT, "slot")
  m.cd_eff = lbl("revive_countdown_effect", m.cd_card, C.TEXT_DARK, false, F.BODY, "left", COUNTDOWN_EFFECT_TEXT)
  for i, row in ipairs(MODE_ROWS) do
    local id = row.id
    local p = "revive_mode_" .. id
    local mcard = card(p .. "_card", bg)
    m.mode_rows[i] = {
      card = mcard,
      price_icon = price_icon(p .. "_price_icon", mcard, row.price_icon),
      button = mk_btn(p .. "_button", mcard, C.BTN_GOLD, C.BTN_GOLD_TEXT, row.label, nil,
        "modes_by_id", id, "on_revive"),
      label = lbl(p .. "_label", mcard, C.TEXT_DARK, true, F.SUBTITLE, "center", row.label),
      price = lbl(p .. "_price", mcard, C.TEXT_GOLD, false, F.SUBTITLE, "left", row.price_text),
      effect = lbl(p .. "_effect", mcard, C.TEXT_DARK, false, F.BODY, "center", row.effect_text),
      status = lbl(p .. "_status", mcard, C.TEXT_SUB, false, F.CAPTION, "center", nil, true),
    }
  end
  m.open_shop = navigation("revive_open_shop_button", ReviveConfig.SHOP_TITLE, false)
  vis = m.shop_vis
  m.shop_title = lbl("revive_shop_title", bg, C.TEXT_DARK, true, F.TITLE, "center", ReviveConfig.SHOP_TITLE)
  m.shop_caption = lbl("revive_shop_countdown_caption", bg, C.TEXT_DARK, true, F.BODY, "right", ReviveConfig.SHOP_COUNTDOWN)
  m.shop_countdown = lbl("revive_shop_countdown_value", bg, C.TEXT_GOLD, true, F.SUBTITLE, "left", nil, true)
  m.shop_back = navigation("revive_shop_back_button", ReviveConfig.SHOP_BACK, true)
  m.shop_card = card("revive_shop_card", bg)
  for i, row in ipairs(SHOP_ROWS) do
    local id = row.id
    local p = "revive_shop_" .. id
    m.shop_rows[i] = {
      button = mk_btn(p .. "_button", m.shop_card, C.BTN_BLUE, C.BTN_BLUE_TEXT, nil, STATUS_BUY,
        "shop_by_id", id, "on_purchase"),
      name = lbl(p .. "_name", m.shop_card, C.TEXT_DARK, true, F.SUBTITLE, "left", row.label),
      price_icon = price_icon(p .. "_price_icon", m.shop_card, row.price_icon),
      price = lbl(p .. "_price", m.shop_card, C.TEXT_GOLD, false, F.SUBTITLE, "left", nil, true),
      level = lbl(p .. "_level", m.shop_card, C.TEXT_DARK, false, F.SUBTITLE, "left", nil, true),
      status = lbl(p .. "_status", m.shop_card, C.TEXT_SUB, false, F.BODY, "left", row.effect_text),
    }
  end
  self._initialized = true
  return self
end

local function layout_shop_row(panel, index)
  local model = panel._m
  local frame, row = model.layout, model.shop_rows[index]
  local rects = frame.shop_rows[index]
  row.digits = #panel._view.shop[index].price_text
  Layout.compute_shop_row(frame, index, row.digits)
  place_rect(panel, row.name, rects.name, frame.subtitle_font)
  place_rect(panel, row.price_icon, rects.price_icon)
  place_rect(panel, row.price, rects.price, frame.subtitle_font)
  place_rect(panel, row.level, rects.level, frame.subtitle_font)
  place_rect(panel, row.status, rects.status, frame.body_font)
  place_rect(panel, row.button, rects.button, frame.subtitle_font)
end

local function layout_nodes(self, sw, sh)
  local m = self._m
  local frame = m.layout
  Layout.compute_revive_into(sw, sh, frame)
  place_rect(self, m.root, frame.screen, nil, sh)
  place_rect(self, m.mask, frame.screen)
  place_rect(self, m.bg, frame.screen)
  place_rect(self, m.open_shop, frame.navigation, frame.subtitle_font)
  place_rect(self, m.shop_back, frame.navigation, frame.subtitle_font)
  place_rect(self, m.shop_title, frame.shop_title, frame.title_font)
  place_rect(self, m.shop_caption, frame.shop_caption, frame.body_font)
  place_rect(self, m.shop_countdown, frame.shop_countdown, frame.subtitle_font)
  place_rect(self, m.shop_card, frame.shop_card)
  for index = 1, #m.shop_rows do layout_shop_row(self, index) end
  place_rect(self, m.cd_card, frame.countdown_card)
  place_rect(self, m.cd_cap, frame.countdown_caption, frame.title_font)
  place_rect(self, m.cd_val, frame.countdown_value, frame.title_font)
  place_rect(self, m.cd_cause, frame.countdown_cause, frame.caption_font)
  place_rect(self, m.cd_eff, frame.countdown_effect, frame.body_font)
  for i, row in ipairs(m.mode_rows) do
    local rects = frame.mode_rows[i]
    place_rect(self, row.card, rects.card)
    place_rect(self, row.label, rects.label, frame.subtitle_font)
    place_rect(self, row.price_icon, rects.price_icon)
    place_rect(self, row.price, rects.price, frame.subtitle_font)
    place_rect(self, row.effect, rects.effect, frame.body_font)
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
  PanelBase.apply_layout(panel, width, height, layout_nodes)
  local waiting = visible and view.shop_source == nil
  local shopping = visible and view.shop_source ~= nil
  set_visible_list(panel, m.vis, visible)
  set_visible_list(panel, m.waiting_vis, waiting)
  set_visible_list(panel, m.shop_vis, shopping)
  expect(panel, m.open_shop, "set_disabled", not waiting)
  expect(panel, m.shop_back, "set_disabled", not shopping)
  local cause_txt = view.death_cause_text or EMPTY_TEXT
  expect(panel, m.cd_cause, "set_visible", waiting and cause_txt ~= EMPTY_TEXT)
  expect(panel, m.cd_cause, "set_text", cause_txt)
  expect(panel, m.cd_val, "set_text", view.countdown_text)
  if shopping then expect(panel, m.shop_countdown, "set_text", view.countdown_text) end
  local fb = (not view.visible and view.feedback_text ~= STATUS_REVIVE_OK) and EMPTY_TEXT or view.feedback_text
  expect(panel, m.fb_text, "set_text", fb)
  for i, row in ipairs(m.mode_rows) do
    local e = view.modes[i]
    expect(panel, row.status, "set_text", e.status_text)
    if row.button.set_disabled ~= nil then expect(panel, row.button, "set_disabled", not waiting or not e.enabled) end
  end
  for i, row in ipairs(m.shop_rows) do
    local e = view.shop[i]
    if row.digits and row.digits ~= #e.price_text then layout_shop_row(panel, i) end
    expect(panel, row.price, "set_text", e.price_text)
    expect(panel, row.level, "set_text", e.level_text)
    expect(panel, row.button, "set_text", e.status_text)
    if row.button.set_disabled ~= nil then expect(panel, row.button, "set_disabled", not shopping or not e.enabled) end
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
  local revive_prot = m.revive_tick ~= nil and (tick == nil or tick <= m.revive_tick)
  if type(lp) ~= "table" then
    if not revive_prot then
      m.revive_tick, b.session_revive_count = nil, 0
      b.death_cause, b.death_cause_text = nil, EMPTY_TEXT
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
  local ld = has_src and source.local_death or nil
  local dc = (type(ld) == "table" and ld.active == true) and ld.cause or nil
  local dc_text = dc ~= nil and DEATH_CAUSE_TEXT[dc] or nil
  if not revive_prot then
    m.revive_tick = nil
    local revive, rc = lp.revive, lp.session_revive_count
    if type(revive) == "table" then
      b.death_cause, b.death_cause_text = dc, dc_text or EMPTY_TEXT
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
      reset_waiting(m, false)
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
    if cur_ep and b.visible and key == TIME_CARD and receipt.revive_remaining_ticks ~= nil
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
