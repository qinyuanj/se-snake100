-- 战斗 HUD 自测：选色入场后 HUD、操控键、榜单开关、Studio GM 入口及多画幅几何（非 Studio 零 GM 节点由离线宿主测试覆盖）。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end

local Bootstrap = require("client.gate.api").Bootstrap
local TF = require("client.test.ui.ui_playtest_framework")
local PH = require("client.test.ui.playtest_helpers")

local STAT_ROWS = { "score", "segments", "speed", "size", "magnet" }
local HUD_CONTROLS = { "hud_card_bg", "hud_status_bg", "btn_toggle_leaderboard" }

local function rects_disjoint(a, b)
  return (a.Position.x + a.Size.x <= b.Position.x + 1) or (b.Position.x + b.Size.x <= a.Position.x + 1)
    or (a.Position.y + a.Size.y <= b.Position.y + 1) or (b.Position.y + b.Size.y <= a.Position.y + 1)
end

local steps = PH.enter_arena_steps(0.8, 1.2, { immortal = 120, check_hidden = "color_modal_bg" }, {
  { name = "clear_held", delay = 0.2, fn = function(r)
    r:assert("clear_sent", Bootstrap.send_gm({ action = "skill.clear" }))
  end },
  TF.scene("战斗 HUD 结构、GM 入口与屏幕几何"),
  { name = "check_hud_and_controls", delay = 0.5, fn = function(r)
    PH.assert_visible_all(r, "", nil, { "hud_card_bg", "hud_status_bg" })
    for _, key in ipairs(STAT_ROWS) do
      PH.assert_visible_all(r, "", nil, { "stat_" .. key .. "_caption", "stat_" .. key .. "_value" }, 12)
    end
    r:assertText("stat_score_caption_text", TF.findNode("stat_score_caption"), "积分")
    r:assertText("stat_segments_caption_text", TF.findNode("stat_segments_caption"), "蛇身节")
    local gm_toggle, hud_card = TF.findNode("gm_toggle"), TF.findNode("hud_card_bg")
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
    local dev = assert(TF.euiManager, "no euiManager"):GetDeviceResolution()
    local rs, names = assert(TF.rootNode, "no rootNode").Size, { table.unpack(HUD_CONTROLS) }
    names[#names + 1] = "gm_toggle"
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
    PH.assert_combat_safe(r, TF.findNode("btn_toggle_leaderboard"))
    PH.assert_combat_safe(r, TF.findNode("btn_open_shop"))
    PH.assert_combat_safe(r, TF.findNode("combat_banner_bg"))
    PH.assert_combat_safe(r, TF.findNode("hud_card_bg"))
    PH.assert_font_min(r, "btn_toggle_leaderboard_text", lb_label, 12)
    PH.log_node_geom("btn_toggle_leaderboard_text", lb_label)
    print(string.format("[TEST:GEOM] hud_viewport resolution=%sx%s root=%sx%s", dev.x, dev.y, rs.x, rs.y))
  end },
})

local function check_caption(r)
  local button, badge = TF.findNode("skill_cast_button"), TF.findNode("skill_cast_badge")
  PH.assert_visible_all(r, "held", nil, { "skill_cast_button", "skill_cast_icon", "skill_cast_badge", "skill_cast_caption" })
  r:assertTouchEnabled("cast_ready", button, true)
  r:assertEqual("mine_icon", TF.findNode("skill_cast_icon").Image, "official://image/14107")
  r:assertText("mine_name", TF.findNode("skill_cast_caption"), "伪装地雷")
  PH.assert_text_fits(r, TF.findNode("skill_cast_caption"))
  r:assert("badge_above_touch", badge.Position.y > button.Position.y + button.Size.y)
  for _, name in ipairs({ "skill_cast_button", "skill_cast_badge", "hud_card_bg", "hud_status_bg" }) do
    PH.assert_combat_safe(r, TF.findNode(name))
  end
end

local function full_badges(r)
  local panel, nodes = PH.open_manual_panel(r, Bootstrap.create_hud, "full_hud")
  local size, ids = assert(TF.rootNode).Size, PH.node_ids()
  panel:Update({ local_entity_id = 7, snakes = { { entity_id = 7, score = 1280,
    buffs = { speed_boots_ticks = 90, giantize_ticks = 60, vacuum_ticks = 30, golden_bell_ticks = 120,
      protection_ticks = 60, mud_slowed = true } } } })
  panel:set_visible(true)
  for _, width in ipairs({ 960, 800, size.x }) do panel:Relayout(width, width == size.x and size.y or 480) end
  PH.assert_stable(r, ids)
  PH.assert_combat_safe(r, nodes.hud_card_bg)
  PH.assert_combat_safe(r, nodes.hud_status_bg)
  local rows, count = {}, 0
  for _, key in ipairs({ "speed_boots", "giantize", "vacuum", "golden_bell", "mud_swamp", "protection" }) do
    local prefix = "status_" .. key
    local badge = nodes[prefix .. "_badge"]
    r:assertVisible(prefix, badge)
    PH.assert_inside(r, badge, nodes.hud_status_bg, prefix)
    PH.assert_text_fits(r, nodes[prefix .. "_name"])
    PH.assert_text_fits(r, nodes[prefix .. "_time"])
    if not rows[badge.Position.y] then rows[badge.Position.y], count = true, count + 1 end
  end
  r:assertEqual("two_buff_rows", count, 2)
  panel:set_visible(false)
  panel:dispose()
end

steps[#steps + 1] = { name = "grant_mine", fn = function(r)
  r:assert("grant_sent", Bootstrap.send_gm({ action = "skill.grant", skill = "DisguiseMine" }))
end }
steps[#steps + 1] = { name = "caption_and_hotspot", delay = 0.6, fn = function(r)
  check_caption(r)
  r.shared.ids = PH.node_ids()
  local button = TF.findNode("skill_cast_button")
  r.shared.left, r.shared.width = button.Position.x, button.Size.x
  PH.click_all(r, { "btn_open_shop" })
end }
steps[#steps + 1] = { name = "battle_shop", delay = 0.3, fn = function(r)
  local bg, button = TF.findNode("revive_modal_bg"), TF.findNode("skill_cast_button")
  PH.assert_visible_all(r, "battle", nil, { "hud_card_bg", "revive_shop_card", "revive_shop_back_button" })
  r:assert("shop_right", bg.Position.x >= assert(TF.rootNode).Size.x / 2 and rects_disjoint(bg, button))
  r:assert("battle_controls", not PH.node_visible("revive_modal_mask") and PH.core_gui_enabled("Joystick")
    and button.TouchEnabled and button.Position.x == r.shared.left and button.Size.x == r.shared.width)
  for _, id in ipairs({ "SNAKE_BODY", "SIZE", "SPEED", "MAGNET", "REVIVE_TIME_CARD" }) do
    for _, suffix in ipairs({ "name", "status", "price", "level", "button_text" }) do
      PH.assert_text_fits(r, TF.findNode("revive_shop_" .. id .. "_" .. suffix))
    end
  end
  PH.click_all(r, { "btn_toggle_leaderboard" })
end }
steps[#steps + 1] = { name = "switch_to_board", delay = 0.3, fn = function(r)
  r:assert("only_board", PH.node_visible("leaderboard_title") and not PH.node_visible("revive_shop_card"))
  PH.click_all(r, { "btn_open_shop" })
end }
steps[#steps + 1] = { name = "switch_to_shop", delay = 0.3, fn = function(r)
  r:assert("only_shop", PH.node_visible("revive_shop_card") and not PH.node_visible("leaderboard_title"))
  PH.click_all(r, { "revive_shop_back_button" })
end }
steps[#steps + 1] = { name = "restore_and_stress", delay = 0.3, fn = function(r)
  check_caption(r)
  PH.assert_stable(r, r.shared.ids)
  full_badges(r)
end }
steps[#steps + 1] = PH.click_step("show_battle_shop", "btn_open_shop")
steps[#steps + 1] = TF.screenshotStep("hud")
TF.runSteps(TF.createRunner("hud_panel"), steps)
