local Layout = require("client.arena_panels.ui_layout")
local PanelBase = require("client.arena_panels.panel_base")
local Config = require("client.arena_panels.revive_config")
local Tokens = require("client.arena_panels.ui_tokens")

local expect, place = PanelBase.expect, PanelBase.place_rect
local colors, fonts, layers = Tokens.COLOR, Tokens.FONT_SIZE, Tokens.Z
local ReviveShop = {}

function ReviveShop.Init(panel, parent, create_button)
  local nodes = {}
  local page = { panel = panel, nodes = nodes, rows = {} }
  local function label(name, container, color, bold, size, align, text)
    return PanelBase.create_label(panel, name, container, color, bold, size, align, layers.MODAL_LABEL,
      text, "slot", nodes, text == nil and Config.STATUS_EMPTY or nil)
  end

  page.title = label("revive_shop_title", parent, colors.TEXT_DARK, true, fonts.TITLE, "center", Config.SHOP_TITLE)
  page.caption = label("revive_shop_countdown_caption", parent, colors.TEXT_DARK, true, fonts.BODY, "right",
    Config.SHOP_COUNTDOWN)
  page.countdown = label("revive_shop_countdown_value", parent, colors.TEXT_GOLD, true, fonts.SUBTITLE, "left")
  page.back = create_button("revive_shop_back_button", parent, nodes)
  local options = PanelBase.card_opts(parent, colors.CARD_CREAM, layers.MODAL_CARD, Tokens.STRETCH.SUB_CARD, Tokens.OPACITY.SOLID)
  local card = PanelBase.create_image(panel, "revive_shop_card", options, "slot", nodes)
  page.card = card
  for index, product in ipairs(Config.SHOP_ROWS) do
    local prefix = "revive_shop_" .. product.id
    page.rows[index] = {
      button = create_button(prefix .. "_button", card, nodes, product.id),
      name = label(prefix .. "_name", card, colors.TEXT_DARK, true, fonts.SUBTITLE, "left", product.label),
      icon = PanelBase.create_image(panel, prefix .. "_price_icon", {
        parent = card, image = product.price_icon, color = colors.TINT_WHITE, opacity = Tokens.OPACITY.SOLID,
        touch_enabled = false, z_order = layers.MODAL_LABEL,
      }, "slot", nodes),
      price = label(prefix .. "_price", card, colors.TEXT_GOLD, false, fonts.SUBTITLE, "left"),
      level = label(prefix .. "_level", card, colors.TEXT_DARK, false, fonts.SUBTITLE, "left"),
      effect = label(prefix .. "_status", card, colors.TEXT_SUB, false, fonts.BODY, "left", product.effect_text),
    }
  end
  return page
end

local function place_row(panel, frame, index, row)
  local rects = frame.shop_rows[index]
  place(panel, row.name, rects.name, frame.subtitle_font)
  place(panel, row.icon, rects.price_icon)
  place(panel, row.price, rects.price, frame.subtitle_font)
  place(panel, row.level, rects.level, frame.subtitle_font)
  place(panel, row.effect, rects.status, frame.body_font)
  place(panel, row.button, rects.button, frame.subtitle_font)
end

function ReviveShop.Relayout(page, frame)
  page.frame = frame
  local panel = page.panel
  expect(panel, page.back, "set_text", frame.battle and "关闭" or Config.SHOP_BACK)
  place(panel, page.back, frame.navigation, frame.subtitle_font)
  place(panel, page.title, frame.shop_title, frame.title_font)
  place(panel, page.caption, frame.shop_caption, frame.body_font)
  place(panel, page.countdown, frame.shop_countdown, frame.subtitle_font)
  place(panel, page.card, frame.shop_card)
  for index, row in ipairs(page.rows) do
    local product = assert(Config.SHOP_ROWS[index])
    expect(panel, row.effect, "set_text", frame.battle and product.battle_effect or product.effect_text)
    place_row(panel, frame, index, row)
  end
end

function ReviveShop.Update(page, view, visible)
  local panel, frame = page.panel, page.frame
  PanelBase.set_visible_list(panel, page.nodes, visible)
  expect(panel, page.title, "set_visible", visible and view.shop_source ~= "battle")
  expect(panel, page.back, "set_disabled", not visible)
  local countdown = visible and view.shop_source == "revive"
  expect(panel, page.caption, "set_visible", countdown)
  expect(panel, page.countdown, "set_visible", countdown)
  if countdown then expect(panel, page.countdown, "set_text", view.countdown_text) end
  for index, row in ipairs(page.rows) do
    local item = view.shop[index]
    if frame and frame.shop_digits[index] ~= #item.price_text then
      Layout.compute_shop_row(frame, index, #item.price_text)
      place_row(panel, frame, index, row)
    end
    expect(panel, row.price, "set_text", item.price_text)
    expect(panel, row.level, "set_text", item.level_text)
    expect(panel, row.button, "set_text", item.status_text)
    if row.button.set_disabled ~= nil then expect(panel, row.button, "set_disabled", not visible or not item.enabled) end
  end
end

return ReviveShop
