local Kernel = require("common.arena_rules.api")
local UiKit = require("client.arena_panels.api")
local ArenaViewApi = require("client.arena_view.api")
local Spoke = require("common.packages.spoke.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")
local H = require("tests.support.arena_test_helpers")
local SkillUiExpectations = require("tests.support.skill_ui_expectations")

local Layout, Tokens, TICK_S, NIL = UiKit.Layout, UiKit.Tokens, 1 / Kernel.Config.TICK_RATE, H.NIL
local STAT_IDS = { "score", "segments", "speed", "size", "magnet" }
local STATUS_IDS = { "speed_boots", "giantize", "vacuum", "golden_bell", "mud_swamp", "protection" }
local ALL_STATUS = { "hud_status_bg" }
for _, id in ipairs(STATUS_IDS) do
  for _, sfx in ipairs({ "_badge", "_name", "_time" }) do ALL_STATUS[#ALL_STATUS + 1] = "status_" .. id .. sfx end
  if id ~= "protection" then ALL_STATUS[#ALL_STATUS + 1] = "status_" .. id .. "_icon" end
end
local VP_SPECS = {
  ["1920x1080"] = { 1, 24, 36, 32 }, ["1920x886"] = { 886 / 1080, 20, 30, 26 },
  ["1280x720"] = { 2 / 3, 16, 24, 21 }, ["720x1280"] = { 0.55, 16, 20, 18 },
}

local function segs(cnt)
  local out = {}
  for i = 1, cnt do out[i] = { x_m = -i, y_m = 0 } end
  return out
end

local function make_snake(opts)
  local o = { entity_id = 7, color_index = 3 }
  for k, v in pairs(opts or {}) do o[k] = v end
  return H.make_snake(o)
end

local function vsnake(opts)
  if opts == false then return { local_entity_id = 7, snakes = {} } end
  local s = make_snake(opts)
  return { local_entity_id = s.entity_id or 7, snakes = { s } }
end

local function full_opts()
  return {
    score = 37, held_skill = "GoldenBell", segments = segs(3),
    attributes = { speed_tier = 7, size_tier = 12, magnet_tier = 3 },
    buffs = {
      speed_boots_ticks = 299, giantize_ticks = 150, vacuum_ticks = 60,
      golden_bell_ticks = 30, protection_ticks = 90, mud_slowed = true,
    },
  }
end

local function boot_hud(manual, sw, sh)
  local f = FakeUiFactory.new()
  local p, tree = UiKit.HudPanel.new(f):Init(), nil
  if manual then
    tree = Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(b) p:attach_spoke(b) end))
  end
  if sw ~= nil then
    assert.is_true(p:Relayout(sw, sh))
    if tree ~= nil then tree:flush() end
  end
  return f, p, f.nodes, tree
end

local function push_snake(p, tree, opts)
  p:Update(vsnake(opts))
  tree:flush()
end

local function snode(n, k) return n[k] or n["status_" .. k] end

local function assert_vis(f, on, off)
  for _, k in ipairs(on or {}) do assert.is_true(assert(snode(f.nodes, k), k):is_effectively_visible(), k) end
  for _, k in ipairs(off or {}) do assert.is_false(assert(snode(f.nodes, k), k):is_effectively_visible(), k) end
end

local function assert_in(r, b, label)
  assert.is_true(r.x >= b.x and r.y >= b.y and r.x + r.w <= b.x + b.w and r.y + r.h <= b.y + b.h, label)
end

local function assert_layout(f, sw, sh, stacks)
  local vp, vis, frame, n = { x = 0, y = 0, w = sw, h = sh }, 0, Layout.new_frame(), f.nodes
  assert.is_true(Layout.compute_into(sw, sh, frame))
  local spec = assert(VP_SPECS[sw .. "x" .. sh])
  assert.are.equal(spec[1], frame.scale)
  for _, it in ipairs(f.order) do
    if it:is_effectively_visible() then
      vis = vis + 1
      local r = it:world_rect()
      assert.is_true(r.w > 0 and r.h > 0, it.name)
      assert_in(r, vp, it.name)
      if it.parent ~= nil then assert_in(r, it.parent:world_rect(), it.name) end
      if it.kind == "EUITextLabel" then
        local primary = it.name == "stat_score_value" or it.name == "stat_segments_value"
        assert.are.equal(it == n.skill_cast_caption and spec[4] or primary and spec[3] or spec[2], it.FontSize, it.name)
        assert.is_true(it.FontSize >= Layout.MIN_FONT_SIZE and it.FontSize <= Tokens.FONT_SIZE.HEADING, it.name)
      end
    end
  end
  assert.is_true(vis > 0)
  local cr, sr = n.hud_card_bg:world_rect(), n.hud_status_bg:world_rect()
  local right = cr.x
  for index, id in ipairs(STAT_IDS) do
    local c, v = n["stat_" .. id .. "_caption"]:world_rect(), n["stat_" .. id .. "_value"]:world_rect()
    if index == 3 then right = cr.x end
    assert.is_true(c.y == v.y and c.x >= right and c.x + c.w <= v.x, id)
    right = v.x + v.w
  end
  for _, id in ipairs(STATUS_IDS) do
    local badge = snode(n, id .. "_badge")
    if stacks then assert.is_true(badge:is_effectively_visible(), id) end
    if badge:is_effectively_visible() then
      local name = snode(n, id .. "_name"):world_rect()
      assert_in(badge:world_rect(), sr, id)
      assert.is_true(name.y + name.h <= snode(n, id .. "_time"):world_rect().y, id)
      if id ~= "protection" then
        local icon = snode(n, id .. "_icon"):world_rect()
        assert.is_true(icon.y + icon.h <= name.y, id)
      end
    end
  end
  local sb, btn, icon, cap = frame.skill_button, n.skill_cast_button, n.skill_cast_icon, n.skill_cast_caption
  if btn ~= nil and btn:is_effectively_visible() then
    local br, ir, scr = btn:world_rect(), icon:world_rect(), cap:world_rect()
    assert.is_true(br.x == sb.x and br.y == sb.y and br.w == sb.w and br.h == sb.h, "skill_cast_button")
    assert.is_true(br.w == br.h and ir.w == ir.h, "skill_cast_icon")
    assert_in(ir, br, "skill_cast_icon")
    assert.is_true(scr.y + scr.h < br.y, "skill_cast_caption")
    assert_in(scr, n.skill_cast_badge:world_rect(), "skill_cast_caption")
  end
end

-- 独立父原点 (ox, oy) 校验组内子节点局部 Position、Size、世界矩形 world_rect 与可选字号。
local function assert_geom(f, ox, oy, specs)
  for _, s in ipairs(specs) do
    local it = assert(f.nodes[s[1]], s[1])
    if s[2] then assert.is_true(it.Position.x == s[2] and it.Position.y == s[3], s[1] .. " pos") end
    if s[4] then assert.is_true(it.Size.width == s[4] and it.Size.height == s[5], s[1] .. " size") end
    if ox ~= nil then
      local r, ew, eh = it:world_rect(), s[4] or it.Size.width, s[5] or it.Size.height
      assert.is_true(r.x == ox + (s[2] or it.Position.x) and r.y == oy + (s[3] or it.Position.y)
        and r.w == ew and r.h == eh, s[1] .. " world")
    end
    if s[6] then assert.are.equal(s[6], it.FontSize, s[1]) end
  end
end

local function assert_stats(n, v1, v2, v3, v4, v5)
  assert.is_true(n.stat_score_value.Text == v1 and n.stat_segments_value.Text == v2
    and n.stat_speed_value.Text == v3 and n.stat_size_value.Text == v4 and n.stat_magnet_value.Text == v5)
end

local function hook(obj, key, wrap)
  local orig = obj[key]
  obj[key] = function(self, ...) return wrap(orig, self, ...) end
end

describe("client.arena_panels HUD 面板", function()
  it("窄屏成长卡分行突出积分和节数，三项属性并排", function()
    local factory, panel, nodes = boot_hud(false, 800, 480)
    local snapshot = full_opts()
    snapshot.held_skill, snapshot.buffs = nil, {}
    panel:Update(vsnake(snapshot))
    assert_vis(factory, { "hud_card_bg" }, ALL_STATUS)
    assert_stats(nodes, "37", "3", "7", "12", "3")
    local primary = nodes.stat_score_value:world_rect()
    local secondary = nodes.stat_speed_value:world_rect()
    assert.is_true(primary.y + primary.h <= secondary.y)
    for index, id in ipairs(STAT_IDS) do
      local caption, value = nodes["stat_" .. id .. "_caption"], nodes["stat_" .. id .. "_value"]
      local label, number = caption:world_rect(), value:world_rect()
      assert.is_true(caption:is_effectively_visible() and value:is_effectively_visible(), id)
      if index <= 2 then
        assert.are.equal(primary.y + (index - 1) * 24, label.y)
        assert.are.equal(label.y, number.y)
        assert.is_true(label.x + label.w <= number.x)
      else
        assert.are.equal(secondary.y, number.y, id)
        assert.are.equal(label.y + label.h, number.y, id)
        assert.are.equal(label.x, number.x, id)
      end
      assert.are.equal(index <= 2, value.FontSize > nodes.stat_speed_value.FontSize, id)
    end
    panel:dispose()
  end)

  it("单效果从首格开始，六效果最多两排，逐个到期后补位清读数，切屏往返不建点", function()
    local factory, panel, nodes = boot_hud(false, 800, 480)
    local count = factory.create_count
    panel:Update(vsnake({ buffs = { protection_ticks = 1 } }))
    local first = nodes.status_protection_name:world_rect()
    assert.are.equal("0.1s", panel:view().protection.text)
    assert.are.equal("1秒", nodes.status_protection_time.Text)
    assert_vis(factory, { "protection_name" }, { "speed_boots_name", "mud_swamp_name" })
    for _, viewport in ipairs({ { 800, 480 }, { 1920, 1441 }, { 720, 1280 }, { 960, 540 }, { 800, 480 } }) do
      panel:Relayout(viewport[1], viewport[2])
      local snapshot = vsnake(full_opts())
      local fields = { "speed_boots_ticks", "giantize_ticks", "vacuum_ticks", "golden_bell_ticks", "mud_slowed", "protection_ticks" }
      local times = { "10.0s", "5.0s", "2.0s", "1.0s", "生效中", "3.0s" }
      if viewport[1] == 800 or viewport[1] == 960 then times = { "10", "5秒", "2秒", "1秒", "生效", "3秒" } end
      for expired = 0, #fields do
        if expired > 0 then snapshot.snakes[1].buffs[fields[expired]] = nil end
        panel:Update(snapshot)
        local rows, top, left = {}, nil, nil
        for index, id in ipairs(STATUS_IDS) do
          local name, time = snode(nodes, id .. "_name"), snode(nodes, id .. "_time")
          local active = index > expired
          assert.are.equal(active, snode(nodes, id .. "_badge"):is_effectively_visible(), id)
          assert.are.equal(active, name:is_effectively_visible(), id)
          assert.are.equal(active, time:is_effectively_visible(), id)
          assert.are.equal(active and times[index] or "", time.Text, id)
          if active then
            local rect = time:world_rect()
            if top ~= rect.y then
              rows[#rows + 1], top, left = rect.y, rect.y, nodes.hud_card_bg:world_rect().x
            end
            assert.are.equal(left, rect.x, id)
            left = rect.x + rect.w + (viewport[1] == 1920 and 8 or 4)
          end
        end
        assert.are.equal(math.ceil((6 - expired) / 3), #rows)
        assert.are.equal(expired < 6, nodes.hud_status_bg:is_effectively_visible())
        if expired == 5 and viewport[1] == 800 then
          assert.are.same(first, nodes.status_protection_name:world_rect())
        end
        assert.are.equal(count, factory.create_count)
      end
    end
    panel:dispose()
  end)

  it("泥巴沼泽只显示服务端权威减速剩余拍数，不按客户端泥坑几何自行推算", function()
    local _, panel, nodes = boot_hud(false, 1280, 720)
    local arena = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    local covering = { {
      entity_id = 21, kind = "MudSwamp", owner_id = 8, color_index = 2,
      x_m = 0, y_m = 0, radius_m = 10, activation_ticks = 0, remaining_ticks = 900,
    } }
    local function project_mud(sequence, slowed, ticks, expected)
      assert.is_true(arena:receive_message(H.make_snapshot({
        seq = sequence, tick = sequence * 3, placed = covering,
        snakes = { make_snake({ entity_id = 7, x_m = 0, y_m = 0, buffs = { mud_slowed = slowed, mud_slowed_ticks = ticks } }) },
      })))
      panel:Update(arena:view())
      assert.are.equal(slowed, nodes.status_mud_swamp_badge:is_effectively_visible())
      assert.are.equal(expected, nodes.status_mud_swamp_time.Text)
    end
    project_mud(1, true, 150, "5.0s")
    arena:advance(0.1)
    panel:Update(arena:view())
    assert.are.equal("5.0s", nodes.status_mud_swamp_time.Text)
    project_mud(2, true, 147, "4.9s")
    project_mud(3, true, 0, "生效中")
    project_mud(4, false, 120, "")
    panel:dispose()
  end)

  it("setter 重入与布局端口抛错恢复：ABA、旧值回写、底板重入与拒写补写均收敛", function()
    local _, p, n = boot_hud(false)
    local card, score, shown, hidden = n.hud_card_bg, n.stat_score_value, nil, nil
    p:Update(vsnake({ score = 1 }))
    hook(card, "set_visible", function(orig, self, vis)
      if not vis and shown == nil then
        p:set_visible(true)
        shown = { card.Visible, score.Visible }
        p:set_visible(false)
        hidden = { card.Visible, score.Visible }
      end
      return orig(self, vis)
    end)
    p:set_visible(false)
    assert.are.same({ { true, true }, { false, false }, false, false }, { shown, hidden, card.Visible, score.Visible })
    p:dispose()

    local src, nested, calls = vsnake({ score = 1 }), nil, 0
    _, p, n = boot_hud(false)
    score = n.stat_score_value
    p:Update(src)
    hook(score, "set_text", function(orig, self, text)
      orig(self, text)
      if text == "2" then
        src.snakes[1].score = 1
        p:Update(src)
        nested = score.Text
      end
    end)
    src.snakes[1].score = 2
    p:Update(src)
    assert.is_true(nested == "1" and score.Text == "1")
    p:dispose()

    local t
    _, p, n, t = boot_hud(true)
    push_snake(p, t, { score = 1 })
    card, score = n.hud_card_bg, n.stat_score_value
    hook(card, "set_visible", function(orig, self, vis)
      if not vis and calls == 0 then
        calls = 1
        p:set_visible(true)
      end
      orig(self, vis)
    end)
    p:set_visible(false)
    t:flush()
    assert.is_true(calls == 1 and card.Visible and score.Visible)
    p:set_visible(false)
    t:flush()
    assert.is_true(not card.Visible and not score.Visible)
    p:dispose()
    t:dispose()

    for _, c in ipairs({
      { UiKit.HudPanel, "hud_card_bg", 200, 56 },
      { UiKit.ColorPanel, "color_modal_mask", 720, 1280, { palette = ArenaViewApi.Config.PALETTE } },
    }) do
      for _, throw_once in ipairs({ false, true }) do
        local f = FakeUiFactory.new()
        local cp = c[1].new(f, c[5]):Init()
        assert.is_true(cp:Relayout(1280, 720))
        if throw_once then
          hook(f, "set_layout_size", function(orig, self)
            self.set_layout_size = orig
            error("layout_fail")
          end)
          local ok, res = pcall(cp.Relayout, cp, 1920, 1080)
          if ok then assert.is_false(res) end
        end
        local root, attempts = f.nodes[c[2]], 0
        hook(root, "set_size", function(orig, self, w, h)
          attempts = attempts + 1
          if attempts == 1 then return false end
          return orig(self, w, h)
        end)
        assert.is_true(cp:Relayout(720, 1280))
        assert.is_true(attempts == 2 and root.Size.width == c[3] and root.Size.height == c[4])
        cp:dispose()
      end
    end
  end)

  it("Init 建齐技能角标等节点且幂等，原生同步写入几何积分并在双 dispose 后停投", function()
    local f, p, n = boot_hud(false)
    local first_cnt, card, score = f.create_count, n.hud_card_bg, n.stat_score_value
    assert.are.equal(SkillUiExpectations.hud_node_count, first_cnt)
    for _, item in ipairs(f.order) do assert.is_false(item.Visible, item.name) end
    for _, name in ipairs({
      "hud_card_bg", "hud_status_bg", "skill_cast_button", "skill_cast_icon", "skill_cast_caption",
    }) do assert.is_not_nil(n[name], name) end
    for _, legacy in ipairs({ "hud_skill_bg", "skill_caption", "skill_slot_bg", "skill_icon", "skill_name" }) do
      assert.is_nil(n[legacy], legacy)
    end
    for _, id in ipairs(STAT_IDS) do
      assert.is_true(n["stat_" .. id .. "_caption"] ~= nil and n["stat_" .. id .. "_value"] ~= nil, id)
    end
    assert.is_true(n.stat_attr_caption == nil and n.stat_attr_value == nil)
    p:Init()
    assert.is_true(f.create_count == first_cnt and #f.order == first_cnt)
    assert.has_error(function() UiKit.HudPanel.new(nil) end)
    assert.is_true(p:Relayout(1280, 720))
    p:Update(vsnake({ score = 73 }))
    assert.is_true(card.Size.width == 216 and score.Text == "73" and card.Visible)
    p:dispose()
    p:dispose()
    local lw, tw, vw = card.set_size_calls, score.set_text_calls, card.set_visible_calls
    p:Relayout(720, 1280)
    p:Update(vsnake({ score = 74 }))
    p:set_visible(false)
    assert.is_true(card.set_size_calls == lw and score.set_text_calls == tw and card.set_visible_calls == vw)
  end)

  it("Update 投影两行成长卡、右下技能按钮、六种效果与只读视图，按 local_player 选蛇且不本地递减", function()
    local f, p, n, tree = boot_hud(true)
    local init_cnt, score_val = f.create_count, n.stat_score_value
    local core = { "hud_card_bg", "skill_cast_button", "skill_cast_icon", "skill_cast_caption" }
    push_snake(p, tree, full_opts())
    assert_vis(f, { "hud_card_bg", "skill_cast_button", "skill_cast_icon", "skill_cast_caption",
      "hud_status_bg", "giantize_icon", "giantize_name" })
    assert.is_nil(n.status_protection_icon)
    for _, r in ipairs({
      { "score", "积分", "37" }, { "segments", "蛇身节", "3" }, { "speed", "速度", "7" },
      { "size", "体型", "12" }, { "magnet", "吸收", "3" },
    }) do
      assert_vis(f, { "stat_" .. r[1] .. "_caption", "stat_" .. r[1] .. "_value" })
      assert.is_true(n["stat_" .. r[1] .. "_caption"].Text == r[2] and n["stat_" .. r[1] .. "_value"].Text == r[3])
    end
    for _, pr in ipairs({
      { "skill_cast_button", "Image", Tokens.ASSET.CIRCLE },
      { "skill_cast_icon", "Image", "official://image/14095" }, { "skill_cast_caption", "Text", "金钟罩" },
      { "speed_boots_icon", "Image", "official://image/14050" }, { "speed_boots_name", "Text", "飞毛腿" },
      { "speed_boots_time", "Text", "10.0s" }, { "giantize_time", "Text", "5.0s" },
      { "vacuum_time", "Text", "2.0s" }, { "golden_bell_time", "Text", "1.0s" },
      { "mud_swamp_icon", "Image", "official://image/21675" }, { "mud_swamp_name", "Text", "泥巴沼泽" },
      { "mud_swamp_time", "Text", "生效中" }, { "protection_name", "Text", "出生保护" },
      { "protection_time", "Text", "3.0s" },
    }) do
      local nd = assert(snode(n, pr[1]), pr[1])
      assert.is_true(nd:is_effectively_visible() and nd[pr[2]] == pr[3], pr[1])
    end

    local view = p:view()
    assert.is_true(view.held_skill == "GoldenBell" and view.buffs.giantize.remaining_ticks == 150
      and view.buffs.vacuum.remaining_ticks == 60 and view.buffs.golden_bell.remaining_ticks == 30
      and view.protection.remaining_ticks == 90)
    H.assert_fields(view.attributes, { speed_tier = 7, size_tier = 12, magnet_tier = 3 })
    local sb = view.buffs.speed_boots
    H.assert_fields(sb, { active = true, remaining_ticks = 299, remaining_s = H.near(299 * TICK_S) })
    H.assert_fields(view.debuffs.mud_swamp, { active = true, remaining_ticks = NIL, remaining_s = NIL })
    for _, c in ipairs({
      { view, "score", 1 }, { view.buffs.speed_boots, "remaining_ticks", 1 }, { view.protection, "active", false },
      { view.attributes, "speed_tier", 1 }, { view.debuffs.mud_swamp, "active", false },
    }) do
      assert.has_error(function() c[1][c[2]] = c[3] end)
    end

    push_snake(p, tree, { score = 10, segments = segs(1), held_skill = "AutoTurret" })
    assert_vis(f, core, ALL_STATUS)
    assert.is_true(n.skill_cast_caption.Text == "自动炮台" and n.skill_cast_icon.Image == "official://image/15178"
      and f.create_count == init_cnt and n.stat_score_value == score_val)
    assert_stats(n, "10", "1", "0", "0", "0")
    for _, sp in ipairs({ { false, false }, { { score = 8 }, true } }) do
      push_snake(p, tree, sp[1])
      H.assert_fields(p:view(), { has_snake = sp[2], held_skill = NIL, held_skill_name = NIL, held_skill_icon = NIL })
      if not sp[2] then
        assert_stats(n, "0", "0", "0", "0", "0")
        assert_vis(f, { "hud_card_bg" }, {
          "skill_cast_button", "skill_cast_icon", "skill_cast_caption", "hud_status_bg",
          "speed_boots_name", "speed_boots_time", "protection_name", "protection_time",
        })
        H.assert_fields(p:view().buffs.speed_boots, { active = false, remaining_ticks = 0, remaining_s = 0 })
        assert.is_false(p:view().debuffs.mud_swamp.active)
      end
    end

    local av = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    local lp = {
      entity_id = 7, account_id = "acc-1", gold_beans = 0, paradise_coins = 0, lifetime_revive_count = 0,
      session_revive_count = 0, upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
    }
    assert.is_true(av:receive_message(H.make_snapshot({
      seq = 1, tick = 10, local_player = lp, snakes = { make_snake({
        score = 3, segments = segs(4), attributes = { speed_tier = 9, size_tier = 4, magnet_tier = 21 },
        buffs = { speed_boots_ticks = 1 },
      }) },
    })))
    for step = 1, 2 do
      if step == 2 then av:advance(10 * TICK_S) end
      p:Update(av:view())
      tree:flush()
      assert_stats(n, "3", "4", "9", "4", "21")
      assert.are.equal("0.1s", n.status_speed_boots_time.Text)
    end
    assert.are.equal(1, p:view().buffs.speed_boots.remaining_ticks)
    local clear_snap = H.make_snapshot({ seq = 2, tick = 12, local_player = lp, snakes = { make_snake() } })
    assert.is_true(av:receive_message(clear_snap))
    p:Update(av:view())
    tree:flush()
    assert.is_true(not p:view().buffs.speed_boots.active and f.create_count == init_cnt)
    assert_vis(f, nil, { "speed_boots_time" })

    local remote = make_snake({
      entity_id = 8, account_id = "acc-2", score = 999, attributes = { speed_tier = 1, size_tier = 2, magnet_tier = 3 },
    })
    local mine = make_snake({
      entity_id = 7, account_id = "acc-1", score = 37, segments = segs(2),
      attributes = { speed_tier = 7, size_tier = 12, magnet_tier = 4 },
    })
    p:Update({ local_player = { entity_id = 7 }, snakes = { remote, mine } })
    tree:flush()
    assert_stats(n, "37", "2", "7", "12", "4")
    assert.are.equal(37, p:view().score)
    p:Update({ local_player = { entity_id = 7 }, snakes = { remote } })
    tree:flush()
    assert.is_true(not p:view().has_snake and n.stat_score_value.Text == "0")
    tree:dispose()
  end)

  it("Relayout 四档视口逐像素几何、字号、同行不重叠与非法分辨率回退", function()
    assert.has_error(function() UiKit.HudPanel.new(FakeUiFactory.new()):Relayout(1920, 1080) end)
    local f, p, n, tree = boot_hud(true)
    local init_cnt, first_nd = f.create_count, f.order[1]
    push_snake(p, tree, full_opts())
    for _, vc in ipairs({
      { 1920, 1080, true, {
        { nil, nil, { { "hud_card_bg", 152, 24, 328, 100 }, { "hud_status_bg", 152, 136, 328, 200 },
          { "skill_cast_button", 1560, 744, 264, 264 } } },
        { 1560, 744, { { "skill_cast_icon_clip", 22, 22, 220, 220 } } },
        { 1582, 766, { { "skill_cast_icon", 0, 0, 220, 220 } } },
        { 1596, 680, { { "skill_cast_caption", 0, 0, 192, 56, 32 } } },
      }, true },
      { 1920, 886, true, {
        { nil, nil, { { "hud_card_bg", 152, 20, 284, 88 }, { "hud_status_bg", 152, 116, 284, 176 },
          { "skill_cast_button", 1564, 602, 216, 216 } } },
        { 152, 20, { { "stat_score_caption", 8, 8, 40, 36, 20 }, { "stat_score_value", 48, 8, 88, 36, 30 },
          { "stat_magnet_caption", 192, 52, 40, 28 }, { "stat_magnet_value", 232, 52, 44, 28 } } },
        { 1564, 602, { { "skill_cast_icon_clip", 18, 18, 180, 180 } } },
        { 1582, 620, { { "skill_cast_icon", 0, 0, 180, 180 } } },
        { 1592, 550, { { "skill_cast_caption", 0, 0, 160, 44, 26 } } },
        { 152, 116, { { "status_speed_boots_icon", 30, 4, 28, 28 }, { "status_speed_boots_name", 0, 32, 88, 24, 20 },
          { "status_speed_boots_time", 0, 56, 88, 24 } } },
        { 344, 208, { { "status_protection_time", 0, 56, 88, 24 } } },
      } },
      { 1280, 720, false, {
        { nil, nil, { { "hud_card_bg", 104, 16 }, { "stat_score_value", nil, nil, nil, nil, 24 } } },
        { 104, 16, { { "stat_score_caption", 4, 4, 32, 28, 16 } } },
      } },
      { 720, 1280, false, {
        { nil, nil, { { "hud_card_bg", 60, 56 }, { "stat_score_caption", nil, nil, nil, nil, 16 },
          { "stat_score_value", nil, nil, nil, nil, 20 } } },
      } },
    }) do
      assert.is_true(p:Relayout(vc[1], vc[2]))
      tree:flush()
      for _, g in ipairs(vc[4]) do assert_geom(f, g[1], g[2], g[3]) end

      if vc[5] then
        assert_geom(f, 152, 24, {
          { "stat_score_caption", 8, 8, 48, 44, 24 }, { "stat_score_value", 56, 8, 104, 44, 36 },
          { "stat_segments_caption", 168, 8, 72, 44, 24 }, { "stat_segments_value", 240, 8, 80, 44, 36 },
          { "stat_speed_caption", 8, 60, 48, 32, 24 }, { "stat_speed_value", 56, 60, 48, 32, 24 },
          { "stat_size_caption", 112, 60, 48, 32, 24 }, { "stat_size_value", 160, 60, 48, 32, 24 },
          { "stat_magnet_caption", 216, 60, 48, 32, 24 }, { "stat_magnet_value", 264, 60, 56, 32, 24 },
        })
        for index, id in ipairs(STATUS_IDS) do
          local left, top = ({ 0, 112, 224, 0, 112, 224 })[index], index <= 3 and 0 or 104
          local prefix = "status_" .. id
          assert_geom(f, 152, 136, { { prefix .. "_badge", left, top, 104, 96 } })
          assert_geom(f, 152 + left, 136 + top, {
            { prefix .. "_name", 0, id == "protection" and 4 or 36, 104, id == "protection" and 60 or 28, 24 },
            { prefix .. "_time", 0, 64, 104, 28, 24 },
          })
          if id ~= "protection" then assert_geom(f, 152 + left, 136 + top, { { prefix .. "_icon", 36, 4, 32, 32 } }) end
        end
      end
      assert_layout(f, vc[1], vc[2], vc[3])
      if vc[2] == 886 then assert.is_true(n.skill_cast_button:world_rect().x > n.stat_score_caption:world_rect().x) end
    end
    assert.is_true(p:Relayout(1920, 886))
    tree:flush()
    for _, bad in ipairs({ { 0, 0 }, { -100, 720 } }) do assert.is_false(p:Relayout(bad[1], bad[2])) end
    assert_geom(f, nil, nil, { { "hud_card_bg", 152, 20 } })
    assert_geom(f, 152, 20, { { "stat_score_caption", 8, 8, 40, 36 } })
    assert.is_true(f.create_count == init_cnt and f.order[1] == first_nd)
    tree:dispose()
  end)

  it("手动树 Memo 零写、#101 隐藏期重显、R4 紧凑排布与超 30s 时长及释放停投", function()
    local f, p, n, tree = boot_hud(true)
    local init_cnt, score, status, card = f.create_count, n.stat_score_value, n.status_speed_boots_time, n.hud_status_bg
    local src, init_w = vsnake({ score = 19, buffs = { speed_boots_ticks = 30 } }), score.set_text_calls
    p:Update(src)
    p:Relayout(1920, 1080)
    assert.are.equal(init_w, score.set_text_calls)
    tree:flush()
    assert.is_true(score.Text == "19" and status.Text == "1.0s")
    local sw, tw, lw = score.set_text_calls, status.set_text_calls, card.set_size_calls
    p:Update(vsnake({ score = 19, buffs = { speed_boots_ticks = 30 } }))
    src.snakes[1].buffs.speed_boots_ticks = 29
    p:Update(src)
    p:Relayout(1920, 1080)
    tree:flush()
    assert.is_true(p:view().buffs.speed_boots.remaining_ticks == 29
      and score.set_text_calls == sw and status.set_text_calls == tw and card.set_size_calls == lw)
    src.snakes[1].score, src.snakes[1].buffs.speed_boots_ticks = 20, 27
    p:Update(src)
    tree:flush()
    assert.is_true(score.Text == "20" and status.Text == "0.9s" and score.set_text_calls == sw + 1
      and status.set_text_calls == tw + 1 and card.set_size_calls == lw and tree.fault == nil)

    for _, st in ipairs({
      { false, { golden_bell_ticks = 150, protection_ticks = 90 }, nil, nil, ALL_STATUS },
      { true, nil, 200,
        { "hud_status_bg", "golden_bell_icon", "golden_bell_name", "golden_bell_time",
          "protection_name", "protection_time" },
        { "speed_boots_name", "giantize_name", "vacuum_name", "mud_swamp_name" },
        { { "golden_bell_badge", 0, 0 }, { "protection_badge", 112, 0 } },
        { { "golden_bell_time", "5.0s" }, { "protection_time", "3.0s" } } },
      { nil, {}, nil, nil, ALL_STATUS },
      { false, { vacuum_ticks = 60 }, nil, nil, { "hud_card_bg", "stat_score_value", "hud_status_bg" } },
      { true, nil, 200, { "hud_status_bg", "vacuum_icon", "vacuum_name", "vacuum_time" },
        { "golden_bell_icon", "golden_bell_name", "golden_bell_time", "protection_name", "protection_time" },
        { { "vacuum_badge", 0, 0 } } },
      { false, nil, nil, nil, ALL_STATUS },
      { true, { vacuum_ticks = 300 }, 200, { "hud_status_bg", "vacuum_name" }, { "speed_boots_name", "giantize_name" },
        { { "vacuum_badge", 0, 0 }, { "vacuum_time", 0, 64 } }, nil, "vacuum_time" },
      { nil, { golden_bell_ticks = 150, mud_slowed = true }, 200, nil, { "vacuum_name" },
        { { "golden_bell_badge", 0, 0 }, { "golden_bell_time", 0, 64 }, { "mud_swamp_badge", 112, 0 } } },
    }) do
      if st[1] ~= nil then p:set_visible(st[1]) end
      if st[2] ~= nil then push_snake(p, tree, { buffs = st[2] }) end
      if st[2] == nil then tree:flush() end
      assert_vis(f, st[4], st[5])
      if st[3] ~= nil then assert.are.equal(st[3], card.Size.height) end
      for _, ps in ipairs(st[6] or {}) do
        local nd = snode(n, ps[1])
        if ps[2] ~= nil then assert.are.equal(ps[2], nd.Position.x, ps[1]) end
        assert.are.equal(ps[3], nd.Position.y, ps[1])
      end
      for _, tx in ipairs(st[7] or {}) do assert.are.equal(tx[2], snode(n, tx[1]).Text, tx[1]) end
      if st[8] ~= nil then
        local r, sb = snode(n, st[8]):world_rect(), card:world_rect()
        assert.is_true(r.y + r.h <= sb.y + sb.h)
      end
    end
    assert.is_true(p:Relayout(1920, 886))
    tree:flush()
    assert_layout(f, 1920, 886, false)

    local bg_r, mud_r = card:world_rect(), n.status_mud_swamp_name:world_rect()
    assert.is_true(mud_r.y + mud_r.h <= bg_r.y + bg_r.h)
    push_snake(p, tree, { buffs = {} })
    assert_vis(f, nil, { "hud_status_bg" })

    push_snake(p, tree, { score = 20, buffs = { golden_bell_ticks = 9000, speed_boots_ticks = 900 } })
    assert.is_true(p:view().buffs.golden_bell.text == "300.0s"
      and n.status_golden_bell_time.Text == "300.0s" and status.Text == "30.0s")
    push_snake(p, tree, { score = 20, buffs = { golden_bell_ticks = 901 } })
    assert.is_true(n.status_golden_bell_time.Text == "30.1s" and f.create_count == init_cnt)
    p:dispose()
    push_snake(p, tree, { score = 21 })
    assert.is_true(score.Text == "20" and not tree.is_detached)
    tree:dispose()
  end)

  it("出生保护与临时 Buff 同文案拍数波动同步刷新只读视图且手动树零待决零写入，展示变化精准置待决", function()
    local f, p, n, tree = boot_hud(true, 1920, 1080)
    local init_cnt = f.create_count

    local src = vsnake({
      score = 19,
      buffs = {
        speed_boots_ticks = 30, giantize_ticks = 60, vacuum_ticks = 90,
        golden_bell_ticks = 120, protection_ticks = 90, mud_slowed = false,
      },
    })
    p:Update(src)
    tree:flush()
    assert.is_nil(tree.fault)
    assert.is_false(tree:has_pending())
    assert.are.equal("3.0s", n.status_protection_time.Text)
    assert.are.equal("1.0s", n.status_speed_boots_time.Text)
    local base = f:write_counts()

    -- 5 行计时状态在 0.1s 同一展示区间内拍数递减：只读视图立即更新，手动树零待决、全量节点零写入。
    for _, step in ipairs({
      { sb = 29, gi = 59, va = 89, gb = 119, pr = 89, label = "全部 5 行计时同文案 -1 拍" },
      { sb = 28, gi = 58, va = 88, gb = 118, pr = 88, label = "全部 5 行计时同文案 -2 拍" },
    }) do
      local buffs = src.snakes[1].buffs
      buffs.speed_boots_ticks, buffs.giantize_ticks = step.sb, step.gi
      buffs.vacuum_ticks, buffs.golden_bell_ticks = step.va, step.gb
      buffs.protection_ticks = step.pr
      local view = p:Update(src)
      assert.is_false(tree:has_pending(), step.label)
      assert.are.same(base, f:write_counts(), step.label)
      H.assert_fields(view.protection, {
        active = true, remaining_ticks = step.pr, remaining_s = H.near(step.pr * TICK_S), text = "3.0s",
      }, step.label .. " protection")
      H.assert_fields(view.buffs.speed_boots, {
        active = true, remaining_ticks = step.sb, remaining_s = H.near(step.sb * TICK_S), text = "1.0s",
      }, step.label .. " speed_boots")
      H.assert_fields(view.buffs.giantize, {
        active = true, remaining_ticks = step.gi, remaining_s = H.near(step.gi * TICK_S), text = "2.0s",
      }, step.label .. " giantize")
      H.assert_fields(view.buffs.vacuum, {
        active = true, remaining_ticks = step.va, remaining_s = H.near(step.va * TICK_S), text = "3.0s",
      }, step.label .. " vacuum")
      H.assert_fields(view.buffs.golden_bell, {
        active = true, remaining_ticks = step.gb, remaining_s = H.near(step.gb * TICK_S), text = "4.0s",
      }, step.label .. " golden_bell")
    end

    -- 仅 SpawnProtection 跨 0.1s 边界（88 -> 87，"3.0s" -> "2.9s"）：置待决，冲刷后仅更新出生保护时间标签。
    src.snakes[1].buffs.protection_ticks = 87
    local pv = p:Update(src)
    assert.are.equal(87, pv.protection.remaining_ticks)
    assert.are.equal("2.9s", pv.protection.text)
    assert.is_true(tree:has_pending())
    assert.are.same(base, f:write_counts())
    tree:flush()
    assert.is_nil(tree.fault)
    assert.is_false(tree:has_pending())
    assert.are.equal("2.9s", n.status_protection_time.Text)
    base.status_protection_time.set_text = base.status_protection_time.set_text + 1
    assert.are.same(base, f:write_counts())

    -- 仅临时 Buff（飞毛腿）跨 0.1s 边界（28 -> 27，"1.0s" -> "0.9s"）：仅更新飞毛腿时间标签。
    src.snakes[1].buffs.speed_boots_ticks = 27
    p:Update(src)
    assert.is_true(tree:has_pending())
    assert.are.same(base, f:write_counts())
    tree:flush()
    assert.is_nil(tree.fault)
    assert.is_false(tree:has_pending())
    assert.are.equal("0.9s", n.status_speed_boots_time.Text)
    base.status_speed_boots_time.set_text = base.status_speed_boots_time.set_text + 1
    assert.are.same(base, f:write_counts())

    local prev_h = n.hud_status_bg.Size.height
    src.snakes[1].buffs.protection_ticks = 0
    p:Update(src)
    assert.is_false(p:view().protection.active)
    assert.is_true(tree:has_pending())
    assert.are.same(base, f:write_counts())
    tree:flush()
    assert.is_nil(tree.fault)
    assert.is_false(tree:has_pending())
    assert_vis(f, { "hud_status_bg", "speed_boots_time" }, { "protection_name", "protection_time" })
    assert.are.equal(prev_h, n.hud_status_bg.Size.height)
    base.status_protection_badge.set_visible = base.status_protection_badge.set_visible + 1
    base.status_protection_name.set_visible = base.status_protection_name.set_visible + 1
    base.status_protection_time.set_visible = base.status_protection_time.set_visible + 1
    base.status_protection_time.set_text = base.status_protection_time.set_text + 1
    assert.are.same(base, f:write_counts())

    -- 随后非正拍数抖动保持零待决与零写入。
    src.snakes[1].buffs.protection_ticks = -3
    p:Update(src)
    assert.is_false(p:view().protection.active)
    assert.are.equal(0, p:view().protection.remaining_ticks)
    assert.is_false(tree:has_pending())
    assert.are.same(base, f:write_counts())

    assert.are.equal(init_cnt, f.create_count)
    p:dispose()
    tree:dispose()
  end)

  it("仅同一存活蛇待确认时清空技能才扩散提示，离场、换蛇和超时不误报", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.HudPanel.new(factory, { on_cast_skill = function() return true end }):Init()
    panel:Relayout(1920, 1080)
    local nodes = factory.nodes
    local btn, cap = nodes.skill_cast_button, nodes.skill_cast_caption
    local function cast()
      panel:Update(vsnake({ held_skill = "MudSwamp" }))
      assert.is_true(btn:simulate_click())
      assert.is_true(btn.Visible and not btn.TouchEnabled)
      assert.are.equal("MudSwamp", panel:view().held_skill)
    end
    cast()
    panel:Update(vsnake({}))
    assert.are.equal("已施放", cap.Text)
    local wave = nodes.skill_cast_wave
    assert.is_true(wave.Visible and cap:is_effectively_visible())
    assert.is_false(btn.Visible or btn.TouchEnabled or nodes.skill_cast_icon.Visible)
    assert.is_false(wave.TouchEnabled == true)
    local start = wave:world_rect().w
    panel:advance_pulse(0.16)
    panel:Update(vsnake({ score = 15 }))
    assert.is_true(wave:world_rect().w > start)
    panel:advance_pulse(0.25)
    assert.is_false(wave.Visible or cap.Visible or btn.Visible)
    for _, source in ipairs({ vsnake(false), vsnake({ entity_id = 9 }), vsnake({ leaving = true }) }) do
      cast()
      panel:Update(source)
      assert.is_false(wave.Visible or cap.Visible or btn.Visible)
    end
    cast()
    panel:advance_pulse(1.01)
    assert.is_true(btn.TouchEnabled)
    panel:Update(vsnake({}))
    assert.is_false(wave.Visible or cap.Visible)
    cast()
    panel:set_visible(false)
    panel:Update(vsnake({}))
    panel:set_visible(true)
    assert.is_false(wave.Visible or cap.Visible)
    cast()
    panel:Update(vsnake({}))
    assert.is_true(wave.Visible)
    panel:dispose()
    panel:advance_pulse(0.1)
    assert.is_false(wave.Visible or cap.Visible or btn.TouchEnabled)
    assert.are.equal(SkillUiExpectations.hud_node_count, factory.create_count)
  end)

  it("拾取弹入高亮，按下圆面与图标下沉，取消复位但名签和热区不动", function()
    local factory, panel, nodes = boot_hud(false, 1920, 1080)
    local button, disc, icon = nodes.skill_cast_button, nodes.skill_cast_disc, nodes.skill_cast_icon
    panel:Update(vsnake({ held_skill = "DisguiseMine" }))
    local hit, caption = button:world_rect(), nodes.skill_cast_caption:world_rect()
    local start = disc:world_rect().w
    assert.is_true(start < 244 and button.Color.a > 0 and button.TouchEnabled)
    panel:advance_pulse(0.08)
    assert.is_true(disc:world_rect().w > start)
    panel:Update(vsnake({ held_skill = "DisguiseMine", score = 12 }))
    panel:advance_pulse(0.16)
    assert.are.equal(244, disc:world_rect().w)
    assert.are.equal(0, button.Color.a)
    local ready, image = disc:world_rect(), icon:world_rect()
    button.OnTouchBegan:Fire()
    assert.are.equal(ready.y + 10, disc:world_rect().y)
    assert.are.equal(image.y + 10, icon:world_rect().y)
    assert.are.same(hit, button:world_rect())
    assert.are.same(caption, nodes.skill_cast_caption:world_rect())
    button.OnTouchEnded:Fire()
    assert.are.same(ready, disc:world_rect())
    assert.are.same(image, icon:world_rect())
    assert.is_true(button.TouchEnabled)
    assert.are.equal(SkillUiExpectations.hud_node_count, factory.create_count)
    panel:dispose()
  end)

  it("右下技能施放按钮：10 技能真源原地切换、门控、触控反馈、布局与 dispose 零残留", function()
    local function same_rgba(c, t)
      return type(c) == "table" and c.r == t[1] and c.g == t[2] and c.b == t[3] and c.a == (t[4] or 255)
    end
    local calls = 0
    local f = FakeUiFactory.new()
    local p = UiKit.HudPanel.new(f, { on_cast_skill = function() calls = calls + 1 end }):Init()
    local n = f.nodes
    local btn, clip, icon, cap = n.skill_cast_button, n.skill_cast_icon_clip, n.skill_cast_icon, n.skill_cast_caption
    assert.is_not_nil(btn)
    assert.is_not_nil(clip)
    assert.is_not_nil(icon)
    assert.is_not_nil(cap)
    for _, legacy in ipairs({ "hud_skill_bg", "skill_caption", "skill_slot_bg", "skill_icon", "skill_name" }) do
      assert.is_nil(n[legacy], legacy)
    end
    assert.are.equal(SkillUiExpectations.hud_node_count, f.create_count)
    assert.is_true(btn.kind == "EUIImage" and icon.kind == "EUIImage" and cap.kind == "EUITextLabel")
    assert.is_true(clip.kind == "EUIClippingNode" and clip.parent == btn and icon.parent == clip)
    assert.are.equal(Tokens.ASSET.CIRCLE, clip.ClippingImage)
    assert.is_true(clip.ClippingEnabled == true and clip.Inverted == false)
    assert.is_true(math.abs(clip.AlphaThreshold - 0.05) < 1e-9)
    for _, mark in ipairs({ n.skill_cast_icon_mark_1, n.skill_cast_icon_mark_2 }) do
      assert.are.equal(btn, mark.parent)
      assert.are_not.equal(clip, mark.parent)
      assert.are_not.equal(icon, mark.parent)
    end
    assert.are.equal(Tokens.ASSET.CIRCLE, btn.Image)
    assert.is_true(Tokens.ASSET_META[Tokens.ASSET.CIRCLE].icon == true)
    assert.is_true(same_rgba(icon.Color, Tokens.COLOR.TINT_WHITE))
    assert.is_true(btn.Visible == false and clip.Visible == false and icon.Visible == false and cap.Visible == false)
    assert.is_true(btn.TouchEnabled == false)

    assert.is_true(p:Relayout(1920, 1080))
    p:Update(vsnake({ held_skill = "GoldenBell" }))
    assert.is_true(btn:is_effectively_visible() and icon:is_effectively_visible() and cap:is_effectively_visible())
    assert.is_true(btn.TouchEnabled == true)
    local disc = n.skill_cast_disc
    assert.is_true(same_rgba(disc.Color, Tokens.COLOR.HUD_SKILL_RING))
    assert.is_true(icon.Image == "official://image/14095" and cap.Text == "金钟罩")
    H.assert_fields(p:view(), { held_skill = "GoldenBell", held_skill_name = "金钟罩", held_skill_icon = "official://image/14095" })

    for _, sp in ipairs(SkillUiExpectations.list) do
      p:Update(vsnake({ held_skill = sp.id }))
      assert.is_true(btn:is_effectively_visible() and btn.TouchEnabled == true, sp.id)
      assert.is_true(btn.Image == Tokens.ASSET.CIRCLE and icon.Image == sp.image and cap.Text == sp.label, sp.id)
      assert.is_true(same_rgba(icon.Color, Tokens.COLOR.TINT_WHITE), sp[1])
      assert.are.equal(SkillUiExpectations.hud_node_count, f.create_count)
    end
    local img_writes = icon.set_image_calls
    p:Update(vsnake({ held_skill = "DisguiseMine" }))
    assert.are.equal(img_writes, icon.set_image_calls)

    btn.OnTouchBegan:Fire()
    assert.is_true(same_rgba(disc.Color, Tokens.COLOR.HUD_SKILL_RING_PRESS))
    assert.are.equal(0, calls)
    btn.OnTouchEnded:Fire()
    assert.is_true(same_rgba(disc.Color, Tokens.COLOR.HUD_SKILL_RING))
    assert.is_true(btn:simulate_click())
    assert.are.equal(1, calls)

    p:set_visible(false)
    assert.is_false(btn:is_effectively_visible())
    assert.is_false(btn.TouchEnabled)
    assert.is_false(btn:simulate_click())
    btn.OnClicked:Fire()
    assert.are.equal(1, calls)
    p:set_visible(true)
    assert.is_true(btn:is_effectively_visible() and btn.TouchEnabled)

    p:Update(vsnake({ held_skill = "InkBomb" }))
    btn.OnTouchBegan:Fire()
    assert.is_true(same_rgba(disc.Color, Tokens.COLOR.HUD_SKILL_RING_PRESS))
    p:Update(vsnake({ score = 1 }))
    assert.is_false(btn:is_effectively_visible())
    assert.is_true(same_rgba(disc.Color, Tokens.COLOR.HUD_SKILL_RING))
    assert.is_false(btn.TouchEnabled)
    btn.OnClicked:Fire()
    assert.are.equal(1, calls)
    H.assert_fields(p:view(), { held_skill = NIL, held_skill_name = NIL, held_skill_icon = NIL })

    p:Update(vsnake({ held_skill = "GoldenBell" }))
    p:pulse_stat("skill")
    assert.are.same(Tokens.COLOR.HUD_ACCENT, cap.TextColor)
    p:advance_pulse(0.30)
    assert.are.same(Tokens.COLOR.HUD_TEXT, cap.TextColor)

    for _, vp in ipairs({ { 1920, 1080 }, { 1920, 886 }, { 1280, 720 }, { 720, 1280 } }) do
      local frame = Layout.new_frame()
      assert.is_true(p:Relayout(vp[1], vp[2]))
      assert.is_true(Layout.compute_into(vp[1], vp[2], frame))
      local spec = assert(VP_SPECS[vp[1] .. "x" .. vp[2]])
      local br, kr, ir, cr = btn:world_rect(), clip:world_rect(), icon:world_rect(), cap:world_rect()
      assert.are.same(frame.skill_button, br)
      assert.is_true(br.w == br.h and br.w > 0, vp[1] .. "x" .. vp[2])
      local fi, fc = frame.skill_button_icon, frame.skill_button_caption
      local expected = { x = br.x + fi.x, y = br.y + fi.y, w = fi.w, h = fi.h }
      assert.are.same(expected, kr, "icon 裁切层子矩形由布局真源提供")
      assert.are.same(expected, ir, "icon 与裁切层同心同尺寸")
      assert.are.same(fc, cr, "独立名签由布局真源提供")
      assert.is_true(ir.w == ir.h, "icon 1:1")
      assert_in(ir, br, "icon inside")
      assert.is_true(cr.x >= br.x and cr.x + cr.w <= br.x + br.w and cr.y + cr.h < br.y, "cap outside")
      assert.are.equal(spec[4], cap.FontSize)
      assert.are.equal(Tokens.ASSET.CIRCLE, btn.Image)
      assert.are.equal(SkillUiExpectations.hud_node_count, f.create_count)
    end

    p:dispose()
    assert.is_false(btn.Visible)
    assert.is_false(clip.Visible)
    assert.is_false(icon.Visible)
    assert.is_false(cap.Visible)
    assert.is_false(btn.TouchEnabled)
    btn.OnClicked:Fire()
    assert.are.equal(1, calls)
    p:Update(vsnake({ held_skill = "InkBomb" }))
    assert.is_false(btn:is_effectively_visible())
    assert.are.equal(1, calls)
  end)
end)
