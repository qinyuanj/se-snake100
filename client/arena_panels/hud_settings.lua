local Layout = require("client.arena_panels.ui_layout")
local PanelBase = require("client.arena_panels.panel_base")
local Tokens = require("client.arena_panels.ui_tokens")

local Settings = {}
local rows = {
  { "pref_size", "skill_button_size", "standard", "large", "技能键：标准", "技能键：大号" },
  { "pref_hand", "handedness", "right", "left", "右手技能", "左手技能" },
  { "pref_density", "hud_density", "compact", "full", "信息：紧凑", "信息：完整" },
  { "pref_caption", "skill_caption_mode", "caption", "icon_only", "独立名签", "纯图标" },
}
local axes = { { key = "x", label = "水平 ", short = "横" }, { key = "y", label = "垂直 ", short = "纵" } }

local function offset_text(frame, spec)
  local label = frame.narrow_hud and spec.short or spec.label
  return PanelBase.pair_text("offset", label, frame.preferences.skill_button_offset[spec.key], "")
end

local function button(panel, menu, name, text, click)
  local colors = Tokens.COLOR
  local node = PanelBase.create_button(panel, menu.prefix .. name, {
    color = colors.GM_BTN, press_color = colors.GM_BTN_PRESS, text_color = colors.HUD_TEXT,
    z_order = menu.layer,
  }, text, "slot", true)
  assert(node:on_click(function()
    if panel._disposed or not menu.enabled or not panel._visible:now() then return end
    click()
    PanelBase.bump(panel._revision)
    if panel._factory._flush_panel then panel._factory:_flush_panel() else PanelBase.sync(panel) end
  end), name)
  return node
end

local function adjust(panel, menu, key, step)
  if not menu.open then return end
  local next_pref = Layout.preferences(panel._frame.preferences)
  local shift = next_pref.skill_button_offset
  shift[key] = math.max(-Layout.OFFSET_LIMIT, math.min(Layout.OFFSET_LIMIT, shift[key] + step))
  panel._factory.change_preferences(next_pref)
end

function Settings.Init(panel, selecting)
  local menu = {
    open = false, rows = {}, axes = {}, selecting = selecting,
    prefix = selecting and "color_" or "", layer = selecting and Tokens.Z.MODAL_LABEL or Tokens.Z.HUD_ACCENT,
  }
  menu.toggle = button(panel, menu, "btn_settings", "设置", function() menu.open = not menu.open end)
  for index, row in ipairs(rows) do
    menu.rows[index] = button(panel, menu, row[1], row[5], function()
      if not menu.open then return end
      local next_pref = Layout.preferences(panel._frame.preferences)
      next_pref[row[2]] = next_pref[row[2]] == row[3] and row[4] or row[3]
      panel._factory.change_preferences(next_pref)
    end)
  end
  for index, axis in ipairs(axes) do
    local name = "pref_" .. axis.key
    menu.axes[index] = {
      label = PanelBase.create_label(panel, menu.prefix .. name .. "_text", nil, Tokens.COLOR.HUD_TEXT, true,
        Tokens.FONT_SIZE.BUTTON, "center", menu.layer, ""),
      minus = button(panel, menu, name .. "_minus", "－", function() adjust(panel, menu, axis.key, -Layout.OFFSET_STEP) end),
      plus = button(panel, menu, name .. "_plus", "＋", function() adjust(panel, menu, axis.key, Layout.OFFSET_STEP) end),
    }
  end
  return menu
end

local function place(panel, node, frame, font, index, column)
  local left, top, width, height = Layout.setting_row(frame, index, column, panel._settings.selecting)
  PanelBase.place(panel, node, left, top, width, height, font, frame.height)
end

function Settings.Relayout(panel, menu, frame)
  local font = Layout.Util.scaled_font(Tokens.FONT_SIZE.BUTTON, frame.scale, Layout.MIN_FONT_SIZE)
  if not menu.selecting and panel._factory.right_joystick then
    PanelBase.place_rect(panel, panel._factory.right_joystick, frame.joystick, nil, frame.height)
  end
  PanelBase.place_rect(panel, menu.toggle, frame.settings_toggle, font, frame.height)
  for index, node in ipairs(menu.rows) do place(panel, node, frame, font, index) end
  for index, spec in ipairs(axes) do
    local axis = menu.axes[index]
    place(panel, axis.label, frame, font, #rows + index, "label")
    place(panel, axis.minus, frame, font, #rows + index, "minus")
    place(panel, axis.plus, frame, font, #rows + index, "plus")
    PanelBase.expect(panel, axis.label, "set_text", offset_text(frame, spec))
  end
end

function Settings.Update(panel, menu, visible)
  menu.enabled = visible
  if not visible then menu.open = false end
  local expect = PanelBase.expect
  expect(panel, menu.toggle, "set_visible", visible)
  expect(panel, menu.toggle, "set_disabled", not visible)
  expect(panel, menu.toggle, "set_text", menu.open and "完成" or "设置")
  local pref = panel._frame.preferences
  for index, row in ipairs(rows) do
    local node = menu.rows[index]
    expect(panel, node, "set_visible", menu.open)
    local unsupported = row[2] == "handedness" and not panel._factory.right_joystick
    expect(panel, node, "set_disabled", not menu.open or unsupported)
    expect(panel, node, "set_text", pref[row[2]] == row[3] and row[5] or row[6])
  end
  for index, spec in ipairs(axes) do
    local axis = menu.axes[index]
    local amount = pref.skill_button_offset[spec.key]
    expect(panel, axis.label, "set_visible", menu.open)
    expect(panel, axis.minus, "set_visible", menu.open)
    expect(panel, axis.plus, "set_visible", menu.open)
    expect(panel, axis.minus, "set_disabled", not menu.open or amount <= -Layout.OFFSET_LIMIT)
    expect(panel, axis.plus, "set_disabled", not menu.open or amount >= Layout.OFFSET_LIMIT)
  end
end

return Settings
