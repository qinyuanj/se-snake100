---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end

local Bootstrap = require("client.gate.api").Bootstrap
local Protocol = require("common.arena_messages.api").Protocol
local dev = require("common.arena_rules.api").DevConfig.GM_ENABLED
local TF = require("client.test.ui.ui_playtest_framework")
local PH = require("client.test.ui.playtest_helpers")
local colors = require("client.arena_panels.api").Tokens.COLOR

local function check_battle(r, nodes)
  local function get(name) return PH.node(nodes, "leaderboard_" .. name) end
  r:assertHidden("no_mask", get("modal_mask"))
  r:assertHidden("no_platform", get("platform_contribution"))
  r:assertHidden("no_coins", get("platform_coins"))
  r:assertVisible("personal", get("self"))
  r:assert("highlight", PH.color_near(get("self").Color, colors.CARD_SELECTED))
  r:assert("still_playing", PH.node_visible("hud_card_bg") and PH.core_gui_enabled("Joystick") == true)
  PH.assert_combat_safe(r, get("modal_bg"))
  PH.assert_inside(r, get("self"), get("modal_bg"), "personal")
  for _, key in ipairs({ "tab_kills_text", "tab_revives_text", "self_rank", "self_value" }) do
    PH.assert_text_fits(r, get(key))
  end
end

local function populate(r, panel, board, name, base)
  local entries = {}
  for index = 1, 10 do
    entries[index] = { rank = index, account_id = "test_" .. index, display_name = name .. index, value = base - index }
  end
  local message = Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, 1, {
    board = board, data_version = 100000, entries = entries, self_entry = { ranked = true, rank = 17, value = base - 17 },
  })
  r:assert(board .. "_accepted", panel:apply_message(message))
end

local function check_rows(r, nodes, name, base)
  local last = nodes.leaderboard_content.Size.y
  for index = 1, 10 do
    local prefix = "leaderboard_row_" .. index
    local rank = nodes[prefix .. "_rank"]
    local labels = PH.prefixed(prefix, { "rank", "player", "value" })
    PH.assert_inside_all(r, nodes.leaderboard_content, nodes, "", labels)
    PH.assert_visible_all(r, "", nodes, labels, 12)
    r:assertText(prefix, rank, tostring(index))
    r:assertText(prefix .. "_player", nodes[labels[2]], name .. index)
    r:assertText(prefix .. "_value", nodes[labels[3]], tostring(base - index))
    r:assert(prefix .. "_order", rank.Position.y + rank.Size.y <= last + 1)
    last = rank.Position.y
  end
  r:assertText("rank_outside_top", nodes.leaderboard_self_rank, "我的名次 17")
  r:assertText("personal_value", nodes.leaderboard_self_value, tostring(base - 17))
end

local steps = PH.enter_arena_steps(0.6, 1.2, { immortal = 120 }, {
  { name = "grant", delay = 0.3, fn = function(r)
    if dev then r:assert("grant_mine", Bootstrap.send_gm({ action = "skill.grant", skill = "DisguiseMine" })) end
  end },
  PH.click_step("open", "btn_toggle_leaderboard", 0.4),
  { name = "live", delay = 0.3, fn = function(r)
    check_battle(r)
    TF.safeClick(r, "leaderboard_tab_revives")
    check_battle(r)
    if dev then
      r:assertText("held", TF.findNode("skill_cast_caption"), "伪装地雷")
      r:assertTouchEnabled("ready", TF.findNode("skill_cast_button"), true)
      TF.safeClick(r, "skill_cast_button")
    end
  end },
  { name = "confirm_and_close", delay = 0.7, fn = function(r)
    if dev then
      local snake = PH.find_local_snake()
      r:assert("consumed", snake and snake.held_skill == nil and not PH.node_visible("skill_cast_button"))
    end
    check_battle(r)
    TF.safeClick(r, "leaderboard_close")
  end },
  { name = "full_boards", delay = 0.2, fn = function(r, shared)
    r:assertHidden("closed", TF.findNode("leaderboard_modal_bg"))
    local panel, nodes = PH.open_manual_panel(r, Bootstrap.create_leaderboard_panel, "manual")
    shared.panel = panel
    shared.nodes, shared.ids = nodes, PH.node_ids()
    populate(r, panel, "kills", "人屠", 900)
    populate(r, panel, "revives", "复活", 500)
    panel:set_visible(true)
    r:assertVisible("full_mask", nodes.leaderboard_modal_mask)
    PH.assert_modal_safe_area(r, nodes.leaderboard_modal_bg, "full")
    for index = 1, 3 do
      r:assertText("podium", nodes["leaderboard_podium_" .. index .. "_player"], "人屠" .. index)
    end
    r:assert("contribution", TF.dispatchClick(nodes.leaderboard_platform_contribution))
    r:assertText("platform_capability", nodes.leaderboard_empty, "平台贡献榜暂未开放")
    r:assert("coins", TF.dispatchClick(nodes.leaderboard_platform_coins))
    r:assertHidden("platform_no_personal", nodes.leaderboard_self)
    panel:set_battle(true)
    check_battle(r, nodes)
    check_rows(r, nodes, "人屠", 900)
    shared.fixed = nodes.leaderboard_self.Position.y
    PH.log_node_geom("battle_board", nodes.leaderboard_modal_bg)
  end },
  { name = "scroll", delay = 0.3, fn = function(r, shared)
    local nodes = shared.nodes
    local list = nodes.leaderboard_list
    PH.assert_inside(r, list, nodes.leaderboard_modal_bg, "list")
    r:assert("scrollable", list.ScrollEnabled and list.ClippingEnabled)
    r:assert("above_self", list.Position.y >= shared.fixed + nodes.leaderboard_self.Size.y)
    shared.overflow = nodes.leaderboard_content.Size.y > list.Size.y
    PH.log_node_geom("list", list)
    PH.log_node_geom("content", nodes.leaderboard_content)
    if shared.overflow then
      list:ScrollToPercent(100, 0, false)
    else
      PH.assert_inside(r, nodes.leaderboard_content, list, "all_rows")
    end
  end },
  { name = "switch", delay = 0.3, fn = function(r, shared)
    local nodes = shared.nodes
    local percent = nodes.leaderboard_list:GetScrollPercent()
    if shared.overflow then r:assert("scrolled", percent >= 99)
    else r:assertEqual("no_scroll", percent, 0) end
    r:assertEqual("fixed_after_scroll", nodes.leaderboard_self.Position.y, shared.fixed)
    r:assert("revives", TF.dispatchClick(nodes.leaderboard_tab_revives))
    check_rows(r, nodes, "复活", 500)
    r:assertEqual("fixed_after_tab", nodes.leaderboard_self.Position.y, shared.fixed)
    PH.assert_stable(r, shared.ids)
    shared.panel:set_visible(false)
    shared.panel:dispose()
    TF.safeClick(r, "btn_toggle_leaderboard")
  end },
  { name = "live_overlay", delay = 0.3, fn = function(r)
    check_battle(r)
    r:assertHidden("no_toggle_overlap", TF.findNode("btn_toggle_leaderboard"))
    r:assertVisible("can_close", TF.findNode("leaderboard_close"))
  end },
  TF.screenshotStep("battle_leaderboard"),
})

TF.runSteps(TF.createRunner("leaderboard_panel"), steps)
