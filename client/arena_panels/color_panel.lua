-- 进房选色面板：全屏 14588 遮罩 + 明亮 31003 底板 + 12 张 11081 奶白子卡。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")
local Tokens = require("client.arena_panels.ui_tokens")
local Layout = require("client.arena_panels.ui_layout")
local PanelBase = require("client.arena_panels.panel_base")
local ReviveConfig = require("client.arena_panels.revive_config")
local Settings = require("client.arena_panels.hud_settings")

local COLOR_COUNT = Kernel.Config.PALETTE.COLOR_COUNT
local LIMITS, PLAYER_KIND = Protocol.LIMITS, Protocol.ENTITY_KINDS.PLAYER
local expect, place_rect, set_visible_list = PanelBase.expect, PanelBase.place_rect, PanelBase.set_visible_list
local scaled_font = Layout.Util.scaled_font
local REQUIRED_METHODS = { "create_label", "create_image", "create_button" }
local STATUS_PROMPT, STATUS_PENDING = "点击色卡入场", "正在入场…"
local HAND_HINT = { right = "左手转向，右手放道具", left = "右手转向，左手放道具" }

local function build_palette_entries(shared_palette)
  if type(shared_palette) ~= "table" then
    error("ColorPanel.new 必须通过 options.palette 传入共享配色表", 3)
  end
  if #shared_palette ~= COLOR_COUNT then
    error("共享配色数量必须与 Config.PALETTE.COLOR_COUNT 一致", 3)
  end
  local colors, views, confirmed_text, seen_rgb, tints = {}, {}, {}, {}, {}
  for i = 1, COLOR_COUNT do
    local src = shared_palette[i]
    local rgb = type(src) == "table" and src.rgb or nil
    if type(src) ~= "table" or src.index ~= i or type(src.name) ~= "string" or #src.name == 0
      or type(rgb) ~= "table" or math.type(rgb.r) ~= "integer"
      or math.type(rgb.g) ~= "integer" or math.type(rgb.b) ~= "integer"
    then
      error("共享配色第 " .. tostring(i) .. " 项格式无效", 3)
    end
    local r, g, b = rgb.r, rgb.g, rgb.b
    local key = tostring(r) .. "," .. tostring(g) .. "," .. tostring(b)
    if r < 0 or r > 255 or g < 0 or g > 255 or b < 0 or b > 255 or seen_rgb[key] then
      error("共享配色须为 0-255 的彼此可区分颜色: " .. tostring(src.name), 3)
    end
    seen_rgb[key] = true
    local entry = { index = i, label = src.name, r = r, g = g, b = b, selected = false, enabled = true }
    colors[i], views[i] = entry, PanelBase.readonly(entry)
    tints[i] = { r, g, b, 255 }
    confirmed_text[i] = "当前配色：" .. src.name
  end
  return colors, views, confirmed_text, tints
end

---@class ClientColorPanel: ClientPanelRuntime
---@field _m table
---@field _revision SpokeState
---@field _visible SpokeState
---@field _grid table
---@field _chrome ClientPanelNode[]
---@field _options table[]
local ColorPanel = {}
ColorPanel.__index = ColorPanel
PanelBase.bind_runtime(ColorPanel)

local function write_selection(panel, pending, confirmed)
  local m = panel._m
  local b = m.backing
  if b.pending_color_index == pending and b.confirmed_color_index == confirmed then return false end
  local selected = pending or confirmed
  b.pending_color_index, b.confirmed_color_index, b.selected_color_index = pending, confirmed, selected
  b.visible = confirmed == nil
  b.status_text = pending ~= nil and STATUS_PENDING or (confirmed and m.confirmed_text[confirmed] or STATUS_PROMPT)
  local enabled = b.visible and pending == nil
  for i = 1, COLOR_COUNT do m.colors[i].selected, m.colors[i].enabled = selected == i, enabled end
  PanelBase.bump(panel._revision)
  return true
end

---@param factory ClientPanelFactory
---@param options table
---@return ClientColorPanel
function ColorPanel.new(factory, options)
  local colors, views, confirmed_text, tints = build_palette_entries(type(options) == "table" and options.palette or nil)
  local preferred = options.preferred_color
  if not PanelBase.is_int_range(preferred, LIMITS.MIN_COLOR_INDEX, LIMITS.MAX_COLOR_INDEX) then preferred = 1 end
  colors[preferred].selected = true
  local backing = {
    visible = true, selected_color_index = preferred, pending_color_index = nil, confirmed_color_index = nil,
    status_text = STATUS_PROMPT, colors = PanelBase.readonly(views),
  }
  return PanelBase.base(factory, "ColorPanel", REQUIRED_METHODS, {
    _m = {
      backing = backing, colors = colors, confirmed_text = confirmed_text, tints = tints, preview = {},
      account_id = type(options) == "table" and options.local_account_id or nil,
      on_select = type(options) == "table" and options.on_select or nil,
      on_shop = options.on_shop,
    },
    _view = PanelBase.readonly(backing), _revision = Spoke.State.new(0), _visible = Spoke.State.new(),
    _grid = Layout.new_color_frame(COLOR_COUNT), _chrome = {}, _options = {},
  }, ColorPanel)
end

---@return ClientColorPanel
function ColorPanel:Init()
  if not PanelBase.begin_init(self) then return self end
  local mask, bg = PanelBase.modal_shell(self, "color", nil, "direct")
  local Z, F, C, cl = Tokens.Z.MODAL_LABEL, Tokens.FONT_SIZE, Tokens.COLOR, PanelBase.create_label
  self._chrome = {
    mask, bg,
    cl(self, "color_title", bg, C.TEXT_DARK, true, F.TITLE, "center", Z, "选择蛇体配色", "direct"),
    cl(self, "color_hint", bg, C.TEXT_SUB, false, F.CAPTION, "center", Z,
      HAND_HINT.right, "direct"),
    cl(self, "color_status", bg, C.TEXT_GOLD, true, F.CAPTION, "center", Z, "", "direct_text"),
  }
  for i, def in ipairs(self._m.colors) do
    local p = "color_" .. tostring(i)
    local options = PanelBase.card_opts(bg, C.CARD_CREAM)
    options.touch_enabled, options.swallow_touch = true, true
    local card = PanelBase.create_image(self, p .. "_card", options, "direct")
    card:set_disabled(true)
    local swatch = PanelBase.create_image(self, p .. "_swatch", {
      parent = card, image = Tokens.ASSET.CIRCLE, touch_enabled = true,
      swallow_touch = true, z_order = Tokens.Z.MODAL_CONTENT,
    }, "direct")
    if swatch.set_color ~= nil then swatch:set_color(def.r, def.g, def.b) end
    if swatch.set_disabled ~= nil then swatch:set_disabled(true) end
    local btn = PanelBase.create_button(self, p .. "_button", {
      parent = card, image = Tokens.ASSET.ROUND_RECT, color = C.BTN_BLUE, press_color = C.BTN_BLUE_PRESS,
      disable_color = C.BTN_DISABLED, text = def.label, text_color = C.BTN_BLUE_TEXT, bold = true,
      font_size = F.BUTTON, stretch = Tokens.STRETCH.BUTTON, z_order = Tokens.Z.MODAL_CONTENT, disabled = true,
    }, def.label, "direct", false)
    if btn.set_disabled ~= nil then btn:set_disabled(true) end
    local idx = i

    local function trigger()
      if self._settings and self._settings.open then return end
      local e = self._view.colors[idx]
      if not self._disposed and self._visible:now() and e ~= nil and e.enabled and self._m.on_select ~= nil then
        self._m.on_select(idx)
      end
    end
    card:on_click(trigger)
    if swatch.on_click ~= nil then swatch:on_click(trigger) end
    if btn.on_click ~= nil then btn:on_click(trigger) end
    self._options[i] = { card = card, swatch = swatch, button = btn, nodes = { card, swatch, btn } }
  end
  local shop = PanelBase.create_button(self, "color_open_shop_button", {
    parent = bg, image = Tokens.ASSET.ROUND_RECT, color = C.BTN_GOLD, disable_color = C.BTN_DISABLED,
    text_color = C.BTN_GOLD_TEXT, bold = true, font_size = F.BUTTON, stretch = Tokens.STRETCH.BUTTON,
    z_order = Tokens.Z.MODAL_CONTENT, disabled = true,
  }, ReviveConfig.SHOP_TITLE, "slot", true, self._chrome)
  shop:on_click(function()
    if self._settings and self._settings.open then return end
    if not self._disposed and self._visible:now() and self._m.shop_ready
      and self._view.pending_color_index == nil and self._m.on_shop then self._m.on_shop() end
  end)
  local preview = self._m.preview
  for index = 1, #self._grid.preview do
    preview[index] = PanelBase.create_image(self, "color_preview_" .. index, {
      parent = bg, image = Tokens.ASSET.CIRCLE, touch_enabled = false, z_order = Tokens.Z.MODAL_CONTENT,
    }, "slot", self._chrome)
  end
  self._m.eye = PanelBase.create_image(self, "color_preview_eye", {
    parent = preview[#preview], image = Tokens.ASSET.CIRCLE, color = C.TEXT_DARK, touch_enabled = false, z_order = Z,
  }, "slot", self._chrome)
  if self._factory.change_preferences then self._settings = Settings.Init(self, true) end
  self._initialized = true
  return self
end

local function layout_nodes(self, sw, sh)
  local grid, ch, scale = self._grid, self._chrome, self._frame.scale
  Layout.color_grid(self._frame, grid)
  if self._settings then Settings.Relayout(self, self._settings, self._frame) end
  local title = scaled_font(Tokens.FONT_SIZE.TITLE, scale, Layout.MIN_FONT_SIZE)
  local caption = scaled_font(Tokens.FONT_SIZE.CAPTION, scale, Layout.MIN_FONT_SIZE)
  local button = scaled_font(Tokens.FONT_SIZE.BUTTON, scale, Layout.MIN_FONT_SIZE)
  expect(self, ch[1], "set_size", sw, sh)
  expect(self, ch[1], "set_position", 0, 0, sh)
  place_rect(self, ch[2], grid.panel, nil, sh)
  place_rect(self, ch[3], grid.title, title)
  place_rect(self, ch[4], grid.hint, caption)
  for index, opt in ipairs(self._options) do
    place_rect(self, opt.card, grid.cards[index])
    place_rect(self, opt.swatch, grid.swatch)
    place_rect(self, opt.button, grid.button, button)
  end
  place_rect(self, ch[5], grid.status, caption)
  place_rect(self, ch[6], grid.shop, button)
  for index, part in ipairs(self._m.preview) do place_rect(self, part, grid.preview[index]) end
  place_rect(self, self._m.eye, grid.eye)
end

local function project(self, width, height, visible)
  if width == nil then
    width, height = self._width:now(), self._height:now()
    visible = self._visible:now() == true and self._view.confirmed_color_index == nil
  end
  PanelBase.apply_layout(self, width, height, layout_nodes)
  local view = self._view
  local mask = visible
  if self._settings then
    Settings.Update(self, self._settings, visible and view.pending_color_index == nil)
    visible = visible and not self._settings.open
    expect(self, self._chrome[4], "set_text", HAND_HINT[self._frame.preferences.handedness])
  end
  local disabled, selected = not visible or view.pending_color_index ~= nil, view.selected_color_index
  expect(self, self._chrome[1], "set_visible", mask)
  for index = 2, #self._chrome do expect(self, self._chrome[index], "set_visible", visible) end
  for _, part in ipairs(self._m.preview) do expect(self, part, "set_rgba", self._m.tints[selected]) end
  expect(self, self._chrome[6], "set_disabled", disabled or not self._m.shop_ready)
  for i = 1, #self._options do
    local opt = self._options[i]
    set_visible_list(self, opt.nodes, visible)
    expect(self, opt.card, "set_disabled", disabled)
    if opt.swatch.set_disabled ~= nil then expect(self, opt.swatch, "set_disabled", disabled) end
    if opt.button.set_disabled ~= nil then expect(self, opt.button, "set_disabled", disabled) end
    if opt.card.set_rgba ~= nil then
      expect(self, opt.card, "set_rgba", i == selected and Tokens.COLOR.CARD_SELECTED or Tokens.COLOR.CARD_CREAM)
    end
  end
  expect(self, self._chrome[5], "set_text", view.status_text)
end

---@param source table?
---@return table
function ColorPanel:Update(source)
  if self._disposed then return self._view end
  PanelBase.assert_init(self, "ColorPanel")
  local ready = self._m.on_shop ~= nil and PanelBase.can_preorder(type(source) == "table" and source.local_player)
  if self._m.shop_ready ~= ready then
    self._m.shop_ready = ready
    PanelBase.bump(self._revision)
  end
  local snake = PanelBase.find_local_snake(source, self._m.account_id)
  if snake ~= nil and snake.kind == PLAYER_KIND
    and PanelBase.is_int_range(snake.color_index, LIMITS.MIN_COLOR_INDEX, LIMITS.MAX_COLOR_INDEX)
  then
    local pending = self._m.backing.pending_color_index
    if pending == snake.color_index then pending = nil end
    write_selection(self, pending, snake.color_index)
  end
  if self._visible:now() == nil then self._visible:set(true) end
  PanelBase.sync(self, project)
  return self._view
end

---@param color_index integer
---@param request_id string
---@return boolean
function ColorPanel:begin_select(color_index, request_id)
  if self._disposed then return false end
  PanelBase.assert_init(self, "ColorPanel")
  local b = self._m.backing
  if self._visible:now() == false or b.confirmed_color_index ~= nil or b.pending_color_index ~= nil
    or type(request_id) ~= "string" or #request_id == 0
    or not PanelBase.is_int_range(color_index, LIMITS.MIN_COLOR_INDEX, LIMITS.MAX_COLOR_INDEX)
  then
    return false
  end
  write_selection(self, color_index, b.confirmed_color_index)
  self._visible:set(true)
  PanelBase.sync(self, project)
  return true
end

---@param visible boolean
---@return boolean
function ColorPanel:set_visible(visible) return PanelBase.set_visible(self, "ColorPanel", visible, project) end

---@param sw number
---@param sh number
---@return boolean
function ColorPanel:Relayout(sw, sh) return PanelBase.relayout(self, sw, sh, project, "ColorPanel", true) end

---@param builder ClientPanelScope
function ColorPanel:attach_spoke(builder)
  PanelBase.assert_init(self, "ColorPanel", "选色面板")
  local visible = builder:call(Spoke.Memo.new(function(memo)
    memo:d(self._revision)
    return memo:d(self._visible) == true and self._view.confirmed_color_index == nil
  end))
  PanelBase.effect(self, builder, function(panel, effect)
    effect:d(panel._revision)
    project(panel, effect:d(panel._width), effect:d(panel._height), effect:d(visible))
  end)
end

return ColorPanel
