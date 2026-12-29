-- 战斗 HUD 自测：选色入场后 HUD、操控键、榜单开关、GM 入口（按 DevConfig 分叉）及多画幅几何。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end

local Kernel = require("common.arena_rules.api")
local TF = require("client.test.ui.ui_playtest_framework")
local PH = require("client.test.ui.playtest_helpers")

local STAT_ROWS = { "score", "segments", "speed", "size", "magnet" }
local HUD_CONTROLS = { "hud_card_bg", "hud_status_bg", "btn_toggle_leaderboard" }
local GM_ENABLED = Kernel.DevConfig.GM_ENABLED == true

local function rects_disjoint(a, b)
  return (a.Position.x + a.Size.x <= b.Position.x + 1) or (b.Position.x + b.Size.x <= a.Position.x + 1)
    or (a.Position.y + a.Size.y <= b.Position.y + 1) or (b.Position.y + b.Size.y <= a.Position.y + 1)
end

local steps = PH.enter_arena_steps(0.8, 2.0, { immortal = 120, check_hidden = "color_modal_bg" }, {
  TF.scene("战斗 HUD 结构、GM 分叉与屏幕几何"),
  { name = "check_hud_and_controls", delay = 0.5, fn = function(r)
    PH.assert_visible_all(r, "", nil, { "hud_card_bg", "hud_status_bg" })
    for _, key in ipairs(STAT_ROWS) do
      PH.assert_visible_all(r, "", nil, { "stat_" .. key .. "_caption", "stat_" .. key .. "_value" }, 12)
    end
    r:assertText("stat_score_caption_text", TF.findNode("stat_score_caption"), "积分")
    r:assertText("stat_segments_caption_text", TF.findNode("stat_segments_caption"), "蛇身节")
    local gm_toggle, hud_card = TF.findNode("gm_toggle"), TF.findNode("hud_card_bg")
    if GM_ENABLED then
      PH.assert_visible_all(r, "", nil, { "gm_toggle" })
      PH.assert_font_min(r, "gm_toggle_label", TF.findNode("gm_toggle_text"), 12)
      -- ADR-0004：GM 入口锚在左侧 HUD 统计卡右侧、与 HUD 同顶对齐，并避让榜单开关与原生摇杆/技能键避让区。
      if gm_toggle ~= nil and hud_card ~= nil then
        r:assert("gm_toggle_right_of_hud", gm_toggle.Position.x >= hud_card.Position.x + hud_card.Size.x - 1)
        r:assertInRange("gm_toggle_top_aligned_with_hud",
          gm_toggle.Position.y + gm_toggle.Size.y, hud_card.Position.y + hud_card.Size.y, 2.0)
        local lb_btn = TF.findNode("btn_toggle_leaderboard")
        r:assert("gm_toggle_disjoint_btn_toggle_leaderboard", lb_btn ~= nil and rects_disjoint(gm_toggle, lb_btn))
      end
    else
      r:assert("gm_toggle_absent_in_prod", gm_toggle == nil)
      r:assert("gm_drawer_absent_in_prod", TF.findNode("gm_drawer") == nil)
    end
    local dev = assert(TF.euiManager, "no euiManager"):GetDeviceResolution()
    local rs, names = assert(TF.rootNode, "no rootNode").Size, { table.unpack(HUD_CONTROLS) }
    if GM_ENABLED then names[#names + 1] = "gm_toggle" end
    PH.assert_visible_all(r, "shot", nil, names)
    for _, name in ipairs(names) do
      local node = TF.findNode(name)
      PH.assert_inside(r, node, nil, name .. "_screen")
      PH.log_node_geom(name, node)
    end
    r:assert("legacy_joystick_node_absent", TF.findNode("joystick_move") == nil)
    r:assert("legacy_skill_button_node_absent", TF.findNode("btn_cast_skill") == nil)
    r:assert("legacy_skill_button_text_absent", TF.findNode("btn_cast_skill_text") == nil)
    r:assert("legacy_hud_skill_card_absent", TF.findNode("hud_skill_bg") == nil and TF.findNode("skill_caption") == nil
      and TF.findNode("skill_slot_bg") == nil and TF.findNode("skill_icon") == nil and TF.findNode("skill_name") == nil)
    r:assertNotNil("skill_cast_button_exists", TF.findNode("skill_cast_button"))
    r:assertNotNil("skill_cast_icon_exists", TF.findNode("skill_cast_icon"))
    r:assertNotNil("skill_cast_caption_exists", TF.findNode("skill_cast_caption"))
    PH.log_node_geom("skill_cast_button", TF.findNode("skill_cast_button"))
    r:assert("native_joystick_enabled", PH.core_gui_enabled("Joystick") == true)
    local local_snake = PH.find_local_snake()
    r:assert("hud_starts_without_skill", local_snake ~= nil and local_snake.held_skill == nil)
    r:assert("skill_button_hidden_without_skill", not PH.node_visible("skill_cast_button"))
    r:assert("skill_button_touch_disabled_without_skill", PH.prop(TF.findNode("skill_cast_button"), "TouchEnabled") == false)
    r:assert("native_jump_button_permanently_disabled", PH.core_gui_enabled("JumpButton") == false)
    local lb_label = TF.findNodeOrFail(r, "btn_toggle_leaderboard_text", "btn_toggle_leaderboard_text")
    PH.assert_font_min(r, "btn_toggle_leaderboard_text", lb_label, 12)
    PH.log_node_geom("btn_toggle_leaderboard_text", lb_label)
    print(string.format("[TEST:GEOM] hud_viewport resolution=%sx%s root=%sx%s", dev.x, dev.y, rs.x, rs.y))
  end },
  TF.screenshotStep("hud"),
})

TF.runSteps(TF.createRunner("hud_panel"), steps)
