-- 进房选色自测：12 个色块与按钮齐备、可见、CoreGui 安全带合规并记录多画幅几何。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end

local TF = require("client.test.ui.ui_playtest_framework")
local PH = require("client.test.ui.playtest_helpers")

local COLOR_COUNT = 12

local steps = {
  TF.scene("初始状态：进房选色面板"),
  { name = "check_color_panel_and_geometry", delay = 1.0, fn = function(r)
    PH.assert_visible_all(r, "", nil, { "color_modal_mask", "color_modal_bg" })
    PH.assert_visible_all(r, "", nil, { "color_title", "color_hint" }, 12)
    r:assertText("color_title_text", TF.findNode("color_title"), "选择蛇体配色")
    local bg = TF.findNode("color_modal_bg")
    PH.assert_visible_all(r, "select", nil, { "color_preview_eye", "color_open_shop_button", "btn_toggle_leaderboard" })
    local shop, board = TF.findNode("color_open_shop_button"), TF.findNode("btn_toggle_leaderboard")
    r:assert("shop_before_board", shop.Position.x + shop.Size.x <= board.Position.x)
    PH.assert_combat_safe(r, shop)
    r:assert("select_blocks_move", PH.core_gui_enabled("Joystick") == false)
    r:assert("player_hint", not PH.text_has("color_hint", "服务端"))
    r.shared.before = PH.node_ids()
    if bg ~= nil then PH.assert_modal_safe_area(r, bg, "color_modal") end
    local vis_sw, vis_btn, missing = 0, 0, ""
    for i = 1, COLOR_COUNT do
      local p = "color_" .. i
      local sw, btn = TF.findNode(p .. "_swatch"), TF.findNode(p .. "_button")
      if sw == nil or btn == nil then
        missing = missing .. " " .. i
      else
        if sw.Visible == true then vis_sw = vis_sw + 1 end
        if btn.Visible == true then vis_btn = vis_btn + 1 end
        r:assertTouchEnabled(p .. "_button_touch", btn, true)
        r:assertTouchEnabled(p .. "_swatch_touch", sw, true)
        r:assertTouchEnabled(p .. "_card_touch", TF.findNode(p .. "_card"), true)
        PH.assert_text_fits(r, TF.findNode(p .. "_button_text"))
      end
      if bg ~= nil then PH.assert_box(r, bg, p .. "_card", nil, { p .. "_swatch", p .. "_button" }) end
    end
    r:assertEqual("color_count_missing", missing, "")
    r:assertEqual("visible_swatch_count", vis_sw, COLOR_COUNT)
    r:assertEqual("visible_button_count", vis_btn, COLOR_COUNT)
  end },
  PH.click_step("pre_shop", "color_open_shop_button"),
  { name = "pre_shop_no_countdown", delay = 0.2, fn = function(r)
    PH.assert_visible_all(r, "pre", nil, { "revive_shop_card", "revive_shop_back_button" })
    r:assert("shop_only", not PH.node_visible("color_modal_bg") and not PH.node_visible("revive_shop_countdown_value")
      and not PH.node_visible("revive_summary_card") and PH.core_gui_enabled("Joystick") == false)
    for _, key in ipairs({ "SNAKE_BODY", "SIZE", "SPEED", "MAGNET", "REVIVE_TIME_CARD" }) do
      PH.assert_text_fits(r, TF.findNode("revive_shop_" .. key .. "_status"))
    end
  end },
  PH.click_step("back_to_color", "revive_shop_back_button"),
  { name = "select_returned", delay = 0.2, fn = function(r)
    r:assert("returned_to_color", PH.node_visible("color_modal_bg") and not PH.node_visible("revive_root"))
    PH.assert_stable(r, r.shared.before)
  end },
  TF.screenshotStep("color_panel"),
}

TF.runSteps(TF.createRunner("color_panel"), steps)
