-- 全态 UI 几何与 Token 守卫：多画幅、满业务数据界面态、父子容器世界坐标、引擎左下原点换算与 dispose 零残留。
local UiKit = require("client.arena_panels.api")
local ArenaViewApi = require("client.arena_view.api")
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")
local H = require("tests.support.arena_test_helpers")
local LuaScan = require("tools.lua_scan")
local lfs = require("lfs")

local VIEWPORTS = {
  { 1920, 1440 }, { 1920, 1199 }, { 1920, 1080 }, { 1280, 720 },
  { 2280, 1080 }, { 2402, 1080 }, { 1920, 886 }, { 720, 1280 },
  { 960, 540 }, { 800, 480 }, { 2400, 1080 }, { 1920, 1441 },
}
local PANEL_FILES = {
  "client/arena_panels/hud_panel.lua", "client/arena_panels/color_panel.lua",
  "client/arena_panels/leaderboard_panel.lua", "client/arena_panels/revive_panel.lua",
  "client/arena_panels/gm_panel.lua", "client/arena_panels/revive_shop.lua",
}
-- 独立字面量清单：GM 五个 Tab 的 ID 契约来自 ADR-0004，不从被测面板读取 GmConfig 自证。
local GM_TAB_IDS = { "attr", "body", "skill", "immortal", "quick" }
local SPOKE_FACADE = "common.packages.spoke.api"

local function read_text(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

-- 复用 tools.lua_scan 剔除注释并解码字面量，单遍扫描裸 Color.New、EUIFrame、未核验资产与深路径 spoke 引用。
local function read_str_chain(s, pos)
  local v, nxt = LuaScan.read_string_literal(s, pos)
  if v == nil then return nil, pos end
  local parts = { v }
  while true do
    local p = LuaScan.skip_space(s, nxt)
    if s:sub(p, p + 1) ~= ".." or s:sub(p, p + 2) == "..." then break end
    local v2, n2 = LuaScan.read_string_literal(s, LuaScan.skip_space(s, p + 2))
    if v2 == nil then break end
    parts[#parts + 1], nxt = v2, n2
  end
  return table.concat(parts), nxt
end

local function scan_source(path, src, meta)
  local sc, theme_vs, spoke_vs = LuaScan.scan(src), {}, {}
  for _ in sc.code:gmatch("%f[%a_]Color%s*%.%s*New%f[^%w_]") do theme_vs[#theme_vs + 1] = path .. ": 裸 Color.New" end
  for _ in sc.code:gmatch("%f[%a_]EUIFrame%f[^%w_]") do theme_vs[#theme_vs + 1] = path .. ": 非法类名 EUIFrame" end

  local s, i, prev = sc.noComments, 1, ""
  local n = #s
  while i <= n do
    i = LuaScan.skip_space(s, i)
    if i > n then break end
    local val, nxt = read_str_chain(s, i)
    if val ~= nil then
      if val == "EUIFrame" then theme_vs[#theme_vs + 1] = path .. ": 非法类名 EUIFrame" end
      if meta ~= nil then
        for uri in val:gmatch("official://[%w/%.]+") do
          uri = uri:gsub("%.+$", "")
          if meta[uri] == nil then theme_vs[#theme_vs + 1] = path .. ": 未核验资产 " .. uri end
        end
      end
      prev, i = "", nxt
    elseif s:sub(i, i):match("[%a_]") then
      local w = s:sub(i):match("^[%a_][%w_]*")
      if w == "Color" then
        local p = LuaScan.skip_space(s, i + 5)
        if s:sub(p, p) == "[" then
          local k, kn = read_str_chain(s, LuaScan.skip_space(s, p + 1))
          local cp = LuaScan.skip_space(s, kn)
          if k == "New" and s:sub(cp, cp) == "]" then theme_vs[#theme_vs + 1] = path .. ": 裸 Color.New" end
        end
      elseif w == "require" and prev ~= "." and prev ~= ":" then
        local p = LuaScan.skip_space(s, i + 7)
        if s:sub(p, p) == "(" then p = LuaScan.skip_space(s, p + 1) end
        local mod = read_str_chain(s, p)
        if mod ~= nil and mod:find("spoke", 1, true) and mod ~= SPOKE_FACADE then
          spoke_vs[#spoke_vs + 1] = path .. ": 仅允许经 " .. SPOKE_FACADE .. " 导入 spoke，禁止引用 " .. mod
        end
      end
      prev, i = w, i + #w
    else
      prev, i = s:sub(i, i), i + 1
    end
  end
  return theme_vs, spoke_vs
end

local function overlaps(a, b)
  return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
end

local function assert_text_fits(node, tag, padding)
  local label = node._label or node
  assert.is_true(label:is_effectively_visible(), tag .. " " .. label.name)
  assert.is_true(#label.Text > 0, label.name)
  local rect, lines = label:world_rect(), 0
  for line in label.Text:gmatch("[^\n]+") do
    lines = lines + 1
    local width = utf8.len(line) * label.FontSize + 2 * (padding or 0)
    assert.is_true(rect.w >= width, tag .. " " .. label.name .. " 需要 " .. width .. "，实际 " .. rect.w)
  end
  assert.is_true(lines > 0 and rect.h >= lines * label.FontSize, tag .. " " .. label.name .. " 行高不足")
end

local function assert_clean(nodes, sw, sh, label)
  local vs, inter, vis_cnt = {}, {}, 0

  local function push(cond, msg)
    if cond then vs[#vs + 1] = msg end
  end

  for _, nd in ipairs(nodes) do
    if nd:is_effectively_visible() then
      vis_cnt = vis_cnt + 1
      local r, name = nd:world_rect(), tostring(nd.name)
      push(r.w <= 0 or r.h <= 0, "零尺寸: " .. name)
      local parent = nd.parent
      while parent do
        if parent.kind == "EUIListView" and parent.ClippingEnabled then
          local clip = parent:world_rect()
          push(r.x < clip.x or r.x + r.w > clip.x + clip.w, "横向裁切: " .. name)
          local top = math.max(r.y, clip.y)
          r.h, r.y = math.max(0, math.min(r.y + r.h, clip.y + clip.h) - top), top
        end
        parent = parent.parent
      end
      push(r.h > 0 and (r.x < -0.5 or r.y < -0.5 or r.x + r.w > sw + 0.5 or r.y + r.h > sh + 0.5), "越界: " .. name)
      push(nd.kind == "EUITextLabel" and nd.FontSize < UiKit.Layout.MIN_FONT_SIZE, "字号过小: " .. name)
      if nd.kind == "EUIImage" and (name:match("^skill_cast_icon") or (nd.Image and nd.Image ~= "")) then
        local meta = UiKit.Tokens.ASSET_META[nd.Image]
        push(not meta, name .. ": 未核验资产 " .. tostring(nd.Image))
        push(meta and meta.icon and r.w ~= r.h, name .. ": 非等比图标")
      end
      if nd.kind == "EUIImage" and nd.is_button == true then
        push(nd.Disabled ~= true and nd.TouchEnabled ~= true, "可用按钮触控被关: " .. name)
        local lbl = nd.children ~= nil and nd.children[1] or nil
        if lbl == nil or lbl.kind ~= "EUITextLabel" then
          vs[#vs + 1] = "按钮缺文案子标签: " .. name
        else
          local lr = lbl:world_rect()
          push(math.abs(lr.x - r.x) > 0.51 or math.abs(lr.y - r.y) > 0.51
            or math.abs(lr.w - r.w) > 0.51 or math.abs(lr.h - r.h) > 0.51, "按钮文案未铺满色块: " .. name)
          push(lbl.TouchEnabled == true, "按钮文案标签拦截触控: " .. name)
        end
      end
      if nd.kind == "EUIImage" and nd.StretchArea ~= nil then
        local st = nd.StretchArea
        push(st.top + st.bottom >= r.h or st.left + st.right >= r.w, "九宫格折叠: " .. name)
      end
      if nd.name:match("_price_icon$") then push(nd.TouchEnabled == true, "价格图标拦截触控: " .. name) end
      if r.h > 0 and (nd.kind == "EUITextLabel" or nd.kind == "EUIButton" or name:match("_price_icon$") ~= nil) then
        inter[#inter + 1] = { name = name, rect = r }
      end
    end
  end
  assert.is_true(vis_cnt > 0, label .. " 无可见节点")

  for i = 1, #inter do
    for j = i + 1, #inter do
      push(overlaps(inter[i].rect, inter[j].rect), "节点重叠: " .. inter[i].name .. " / " .. inter[j].name)
    end
  end

  local seen, out = {}, {}
  for _, m in ipairs(vs) do
    if not seen[m] then seen[m], out[#out + 1] = true, m end
  end
  table.sort(out)
  assert.are.same({}, out, label .. ":\n" .. table.concat(out, "\n"))
end

local function full_hud_snap()
  local segs = {}
  for i = 1, 12 do segs[i] = { x_m = -i, y_m = 0 } end
  return {
    tick = 120, local_player = { entity_id = 7 },
    snakes = { H.make_snake({
      entity_id = 7, score = 1280, segments = segs, held_skill = "GoldenBell",
      attributes = { speed_tier = 7, size_tier = 12, magnet_tier = 3 },
      buffs = {
        speed_boots_ticks = 90, giantize_ticks = 60, vacuum_ticks = 30,
        golden_bell_ticks = 30, protection_ticks = 60, mud_slowed = true,
      },
    }) },
  }
end

local function full_lb_msg(bid, ver)
  local entries, kind = {}, Protocol.ENTITY_KINDS.PLAYER
  for i = 1, 10 do entries[i] = { rank = i, account_id = "acc-" .. bid .. "-" .. i, value = 1000 - i, kind = kind } end
  return { type = Protocol.MESSAGE_TYPES.LEADERBOARD, board = bid, data_version = ver, entries = entries }
end

local function full_revive_snap()
  local M, shop = Protocol.REVIVE_MODES, {}
  for _, sp in ipairs({
    { "SNAKE_BODY", 99 }, { "SIZE", 30 }, { "SPEED", 30 }, { "MAGNET", 30 }, { "REVIVE_TIME_CARD", 99 },
  }) do
    shop[sp[1]] = { level = 1, max_level = sp[2], price_gold_beans = 5, at_max_level = false }
  end
  return {
    tick = 100,
    local_player = {
      entity_id = 7, shop = shop,
      revive = { total_ticks = 240, remaining_ticks = 180, available_modes = { M.FREE, M.PARADISE_COIN, M.KEEP_REVIVE },
        death_cause = "DisguiseMine", pre_death_score = 5129, pre_death_segments = 512, pre_death_held_skill = "InkBomb" },
    },
  }
end

local CART_ROOT_WIDTH = 1920
local CART_SHOTS = {
  { w = 1280, h = 720, root_h = 1080, cart = { x = 32, y = 214, w = 58, h = 60 } },
  { w = 1185, h = 889, root_h = 1441, cart = { x = 29, y = 198, w = 54, h = 55 } },
  { w = 1345, h = 1009, root_h = 1441, cart = { x = 32, y = 224, w = 64, h = 64 } },
}

local function assert_clear_of_cart(node, shot)
  local rect = node:world_rect()
  local sx, sy = shot.w / CART_ROOT_WIDTH, shot.h / shot.root_h
  local pixels = { x = rect.x * sx, y = rect.y * sy, w = rect.w * sx, h = rect.h * sy }
  assert.is_false(overlaps(pixels, shot.cart), node.name .. " 被购物车遮挡 " .. shot.w .. "×" .. shot.h)
end

local function revive_shop_snap(card_level, card_max, card_maxed)
  local U, M, shop = Protocol.UPGRADES, Protocol.REVIVE_MODES, {}
  for _, sp in ipairs({
    { U.SNAKE_BODY, 3, 99, false }, { U.SPEED, 20, 20, true },
    { U.SIZE, 2, 20, false }, { U.MAGNET, 1, 20, false },
    { U.REVIVE_TIME_CARD, card_level, card_max, card_maxed },
  }) do shop[sp[1]] = { level = sp[2], max_level = sp[3], price_gold_beans = 60, at_max_level = sp[4] } end
  return {
    tick = 240,
    local_player = {
      entity_id = 7, gold_beans = 320, paradise_coins = 48, shop = shop,
      revive = { total_ticks = 300, remaining_ticks = 150,
        death_cause = "Scalpel", pre_death_score = 39, pre_death_segments = 3,
        available_modes = { M.FREE, M.PARADISE_COIN, M.KEEP_REVIVE } },
    },
  }
end

local function project_full_states(sw, sh)
  local rev_snap = revive_shop_snap(98, 99, false)
  local rev_snap_max = revive_shop_snap(99, 99, true)

  local states = {}
  for _, sp in ipairs({
    { "战斗 HUD", UiKit.HudPanel, function(p) p:Update(full_hud_snap()) end },
    { "进房选色", UiKit.ColorPanel, function(p) p:Update(nil) end, { palette = ArenaViewApi.Config.PALETTE } },
    { "排行榜", UiKit.LeaderboardPanel, function(p)
      p:apply_message(full_lb_msg(Protocol.LEADERBOARD_BOARDS.KILLS, 1))
      p:apply_message(full_lb_msg(Protocol.LEADERBOARD_BOARDS.REVIVES, 1))
      p:set_visible(true)
    end },
    { "复活等待", UiKit.RevivePanel, function(p) p:Update(rev_snap) end },
    { "永久强化", UiKit.RevivePanel, function(p) p:Update(rev_snap) end, nil, true },
    { "永久强化（减时卡满级）", UiKit.RevivePanel, function(p) p:Update(rev_snap_max) end, nil, true },
    { "开发期 GM 面板", UiKit.GmPanel, function(p)
      p:Update(full_hud_snap())
      p:set_mode(true, false)
    end },
  }) do
    local f, tree = FakeUiFactory.new(), nil
    local p = sp[2].new(f, sp[4]):Init()
    if p.attach_spoke ~= nil then
      tree = Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(b) p:attach_spoke(b) end))
    end
    p:Relayout(sw, sh)
    sp[3](p)
    if tree ~= nil then
      tree:flush()
      if sp[5] then
        assert.is_true(f.nodes.revive_open_shop_button:simulate_click())
        tree:flush()
        assert.is_true(f.nodes.revive_shop_card:is_effectively_visible())
      end
      assert.is_nil(tree.fault)
      tree:dispose()
    end
    states[#states + 1] = { name = sp[1], factory = f, panel = p }
  end
  return states
end

describe("全态 UI 几何与 Token 守卫", function()
  it("HUD、选色、榜单和 DevGM 使用 Memo 投影，宿主冲刷只有统一出口", function()
    for _, path in ipairs({ PANEL_FILES[1], PANEL_FILES[2], PANEL_FILES[3], PANEL_FILES[5] }) do
      local src = read_text(path)
      assert.is_truthy(src:find("Spoke.Memo.new", 1, true), path)
      assert.is_truthy(src:find("PanelBase.effect", 1, true), path)
    end
    local src = read_text("client/gate/bootstrap.lua")
    assert.is_falsy(src:find("reconcile_current_mode", 1, true))
    local _, flushes = src:gsub("tree:flush%(%s*%)", "")
    local _, exits = src:gsub("flush_ui%(session%)", "")
    assert.is_true(flushes == 1 and exits == 2)
  end)

  it("面板层零裸 Color.New、零未核验资源 URI、零 EUIFrame", function()
    local vs = {}
    for _, path in ipairs(PANEL_FILES) do
      local tvs = scan_source(path, read_text(path), UiKit.Tokens.ASSET_META)
      for _, msg in ipairs(tvs) do vs[#vs + 1] = msg end
    end
    assert.are.same({}, vs, table.concat(vs, "\n"))
  end)

  it("UI 静态契约负例自测：拦截变形调用、拼接/转义资源与隐藏引用且不误报注释字符串", function()
    local meta = UiKit.Tokens.ASSET_META

    local function hits(vs, needle)
      local n = 0
      for _, m in ipairs(vs) do
        if m:find(needle, 1, true) then n = n + 1 end
      end
      return n
    end

    local color_bad = table.concat({
      "local a = Color . New(1, 2, 3, 4)",
      'local b = Color["New"](1, 2, 3, 4)',
      "local c = _G.Color.New(1, 2, 3, 4)",
    }, "\n")
    assert.are.equal(3, hits(scan_source("fixture_color.lua", color_bad, meta), "Color.New"))

    local frame_bad = 'local a = World:CreateUnit("EUI" .. "Frame", {})\nlocal b = "\\x45UIFrame"\n'
    assert.are.equal(2, hits(scan_source("fixture_frame.lua", frame_bad, meta), "EUIFrame"))
    local uri_bad = 'local a = node:set_image("official\\x3a//image/99999")\nlocal b = "official" .. "://image/99998"\n'
    local uri_text = table.concat(scan_source("fixture_uri.lua", uri_bad, meta), "\n")
    assert.is_truthy(uri_text:find("99999", 1, true), uri_text)
    assert.is_truthy(uri_text:find("99998", 1, true), uri_text)

    local spoke_ok = table.concat({
      'local S = require("common.packages.spoke.api")',
      [=[local E = require("common.packages.s\x70oke.api")]=],
      [=[local C = require("common.packages." .. "spoke.api")]=],
    }, "\n")
    local _, ok_svs = scan_source("fixture_spoke_facade.lua", spoke_ok)
    assert.are.same({}, ok_svs)
    for _, deep in ipairs({
      'local S = require("common.packages.spoke.runtime.epoch")',
      [=[local S = require("common.packages.s\x70oke.reactive.state")]=],
      [=[local S = require("common.packages." .. "spoke.reactive.memo")]=],
      'local S = require("common.packages.spoke_eggy.api")',
    }) do
      local _, svs = scan_source("fixture_spoke_deep.lua", deep)
      assert.are.equal(1, #svs, deep)
      assert.is_truthy(svs[1]:find("禁止引用", 1, true), svs[1])
    end

    local clean = table.concat({
      "-- Color . New() EUIFrame require('common.packages.spoke.api') official://image/99999",
      "--[[ 注释里的 Color.New、EUIFrame 与 spoke 字样都不是调用 ]]",
      'local note = "Color.New 与 EUIFrame 字样与 spoke 文本"', 'local page_note = "EUIFrame 只是说明文案"',
      "local texture_token = Tokens.ASSET.ROUND_RECT", "node:set_image(texture_token)",
      'local label_handle = factory:create_label("score_value", { text = note })',
      "return page_note, label_handle",
    }, "\n")
    local ctvs, csvs = scan_source("clean.lua", clean, meta)
    assert.are.same({}, ctvs)
    assert.are.same({}, csvs)
  end)

  it("Token 表满足 4px 栅格、受控字阶、单调递增 Z 层与安全九宫格", function()
    local tokens, last_z = UiKit.Tokens, -1
    for name, v in pairs(tokens.SPACE) do assert.are.equal(0, v % tokens.GRID, name) end
    for name, v in pairs(tokens.FONT_SIZE) do assert.are.equal(0, v % tokens.GRID, name) end
    for _, name in ipairs({
      "HUD_BG", "HUD_CONTENT", "HUD_ACCENT", "PANEL_BG", "PANEL_CONTENT", "PANEL_LABEL",
      "MODAL_MASK", "MODAL_PANEL", "MODAL_CARD", "MODAL_CONTENT", "MODAL_LABEL", "TOAST",
    }) do
      local v = assert(tokens.Z[name], "缺少 Z." .. name)
      assert.is_true(v > last_z, "Z." .. name)
      last_z = v
    end
    for uri, meta in pairs(tokens.ASSET_META) do
      if meta.stretch ~= nil then
        assert.is_true(meta.stretch[1] + meta.stretch[2] < meta.h and meta.stretch[3] + meta.stretch[4] < meta.w, uri)
      end
    end
    for name, st in pairs(tokens.STRETCH) do assert.is_true(st.top == st.bottom and st.left == st.right, name) end
    assert.is_nil(tokens.COLOR.SKILL_BTN_PRESS)
    assert.is_nil(tokens.COLOR.SKILL_BTN_DISABLED)
    assert.is_nil(tokens.COLOR.HUD_SLOT)
    assert.is_nil(tokens.ASSET.SKILL_BTN)
    assert.is_nil(tokens.ASSET.SKILL_BTN_PRESS)
    assert.is_nil(tokens.ASSET.SKILL_SLOT)
    assert.is_nil(tokens.ASSET_META["official://image/11084"])
    assert.is_true(type(tokens.COLOR.HUD_SKILL_RING) == "table" and type(tokens.COLOR.HUD_SKILL_RING_PRESS) == "table")
    assert.is_true(tokens.COLOR.HUD_SKILL_RING[1] ~= tokens.COLOR.HUD_SKILL_RING_PRESS[1]
      or tokens.COLOR.HUD_SKILL_RING[2] ~= tokens.COLOR.HUD_SKILL_RING_PRESS[2]
      or tokens.COLOR.HUD_SKILL_RING[3] ~= tokens.COLOR.HUD_SKILL_RING_PRESS[3])
    assert.is_true(tokens.ASSET_META[tokens.ASSET.CIRCLE] ~= nil and tokens.ASSET_META[tokens.ASSET.CIRCLE].icon == true)
    assert.is_nil(tokens.ASSET_META["official://image/10059"])
    assert.is_nil(tokens.ASSET_META["official://image/10060"])
    assert.is_nil(read_text("client/gate/bootstrap.lua"):find("set_font_size(20)", 1, true))
  end)

  it("平板不放大阅读字阶，施放区按短边锚定并完整显示四字技能名", function()
    local factory, snap = FakeUiFactory.new(), full_hud_snap()
    local panel = UiKit.HudPanel.new(factory):Init()
    local frame = UiKit.Layout.new_frame()
    for _, viewport in ipairs(VIEWPORTS) do
      local width, height = viewport[1], viewport[2]
      assert.is_true(UiKit.Layout.compute_into(width, height, frame))
      assert.is_true(panel:Relayout(width, height))
      local nodes, tag = factory.nodes, width .. "x" .. height
      local button, caption = nodes.skill_cast_button:world_rect(), nodes.skill_cast_caption
      for _, skill in ipairs({
        { "DisguiseMine", "伪装地雷" }, { "AutoTurret", "自动炮台" },
        { "InkBomb", "墨汁炸弹" }, { "MudSwamp", "泥巴沼泽" },
      }) do
        snap.snakes[1].held_skill = skill[1]
        panel:Update(snap)
        assert.are.equal(skill[2], caption.Text, tag)
        if width == 1920 and height >= 1080 then
          assert.is_true(caption:world_rect().w >= 4 * 32 + 24, tag .. " 四字名签含安全边距至少需要 152 px")
        end
        assert_text_fits(caption, tag, 12)
      end
      local badge = nodes.skill_cast_badge:world_rect()
      assert.are.same(frame.skill_button_caption, badge)
      assert.are.same(badge, caption:world_rect())
      assert.are.equal(button.x + button.w / 2, badge.x + badge.w / 2)
      assert.is_true(badge.y + badge.h < button.y, tag)
      assert.is_false(nodes.skill_cast_badge.TouchEnabled == true)
      for _, area in ipairs({ frame.gm_drawer, frame.gm_toggle, frame.leaderboard_toggle, frame.joystick, frame.scene_core }) do
        assert.is_false(overlaps(area, badge) or overlaps(area, button), tag)
      end
      if width == 1920 and height == 1080 then
        panel:advance_pulse(0.25)
        assert.are.same({ x = 1560, y = 744, w = 264, h = 264 }, button)
        assert.are.equal(680, badge.y)
        assert.are.equal(244, nodes.skill_cast_disc:world_rect().w)
        assert.are.equal(220, nodes.skill_cast_icon:world_rect().w)
      end
      if width == 1920 and height >= 1080 then
        assert.are.equal(32, caption.FontSize, tag)
        assert.are.equal(36, nodes.stat_score_value.FontSize, tag)
      end
      if width == 1920 and height >= 1080 then assert.are.equal(264, button.w, tag) end
      assert.is_true(button.w >= 120, tag)
    end
    panel:dispose()
    factory:dispose()
  end)

  it("十种技能的主图和角标都须登记，动态未登记引用不得通过", function()
    local factory, snap = FakeUiFactory.new(), full_hud_snap()
    local panel = UiKit.HudPanel.new(factory):Init()
    panel:Relayout(1920, 1080)
    for _, spec in ipairs(require("tests.support.skill_ui_expectations").list) do
      snap.snakes[1].held_skill = spec.id
      panel:Update(snap)
      assert.are.equal(spec.image, factory.nodes.skill_cast_icon.Image)
      assert_clean(factory.order, 1920, 1080, spec.id)
    end
    for _, name in ipairs({ "skill_cast_icon", "skill_cast_icon_mark_1" }) do
      local node = assert(factory.nodes[name])
      local original = node.Image
      node:set_image("official://image/99999")
      local ok, err = pcall(assert_clean, factory.order, 1920, 1080, name)
      node:set_image(original)
      assert.is_false(ok, name)
      assert.is_truthy(tostring(err):find("未核验资产 official://image/99999", 1, true), tostring(err))
    end
    panel:dispose()
  end)

  it("HUD 右下技能按钮在十二档画幅下满足圆形等比、1:1 原色图标、受控字阶与安全区内不重叠", function()
    local C, ASSET, F = UiKit.Tokens.COLOR, UiKit.Tokens.ASSET, UiKit.Tokens.FONT_SIZE
    local function same_rgba(c, t)
      return type(c) == "table" and c.r == t[1] and c.g == t[2] and c.b == t[3] and c.a == (t[4] or 255)
    end
    for _, vp in ipairs(VIEWPORTS) do
      local sw, sh, label = vp[1], vp[2], "HUD 技能按钮 " .. vp[1] .. "x" .. vp[2]
      local f = FakeUiFactory.new()
      local p = UiKit.HudPanel.new(f):Init()
      p:Relayout(sw, sh)
      p:Update(full_hud_snap())
      local frame = UiKit.Layout.new_frame()
      assert.is_true(UiKit.Layout.compute_into(sw, sh, frame))
      local btn, icon, cap = assert(f.nodes.skill_cast_button), assert(f.nodes.skill_cast_icon), assert(f.nodes.skill_cast_caption)
      assert.is_true(btn:is_effectively_visible() and icon:is_effectively_visible() and cap:is_effectively_visible(), label)
      assert.is_true(btn.TouchEnabled == true and btn.Image == ASSET.CIRCLE, label)
      local disc = f.nodes.skill_cast_disc
      assert.is_true(disc:is_effectively_visible() and disc.Image == ASSET.CIRCLE and same_rgba(disc.Color, C.HUD_SKILL_RING), label)
      local br, ir, cr = btn:world_rect(), icon:world_rect(), cap:world_rect()
      assert.are.same(frame.skill_button, br, label)
      assert.is_true(br.w == br.h, label)
      assert.is_true(ir.w == ir.h and ir.w > 0, label)
      assert.is_true(same_rgba(icon.Color, C.TINT_WHITE), label)
      assert.are.equal("official://image/14095", icon.Image, label)
      local dr = disc:world_rect()
      assert.is_true(dr.w == dr.h and dr.w < br.w and dr.w > ir.w, label)
      for _, rect in ipairs({ dr, ir }) do
        assert.are.equal(br.x + br.w / 2, rect.x + rect.w / 2, label)
        assert.are.equal(br.y + br.h / 2, rect.y + rect.h / 2, label)
      end
      assert.is_true(cr.x >= br.x and cr.x + cr.w <= br.x + br.w and cr.y + cr.h < br.y, label)
      assert.are.equal("金钟罩", cap.Text, label)
      local exp_font = UiKit.Layout.Util.scaled_font(F.SUBTITLE, frame.scale, UiKit.Layout.MIN_FONT_SIZE)
      assert.are.equal(exp_font, cap.FontSize, label)
      assert.is_true(cap.FontSize <= F.SUBTITLE, label)
      assert_clean(f.order, sw, sh, label)
      p:dispose()
    end
  end)

  it("十二档画幅下六枚独立徽章只占两排，完整显示名称、倒计时且不拦截转向", function()
    local factory, frame = FakeUiFactory.new(), UiKit.Layout.new_frame()
    local panel = UiKit.HudPanel.new(factory):Init()
    local nodes, count = factory.nodes, factory.create_count
    panel:Update(full_hud_snap())
    for _, viewport in ipairs(VIEWPORTS) do
      local width, height = viewport[1], viewport[2]
      local tag = width .. "x" .. height
      assert.is_true(panel:Relayout(width, height))
      assert.is_true(UiKit.Layout.compute_into(width, height, frame))
      local card = nodes.hud_card_bg:world_rect()
      assert.is_true(card.y == frame.hud_top and card.x >= frame.content_left, tag)
      assert.is_false(overlaps(card, frame.core_top_left), tag)
      for _, id in ipairs({ "score", "segments", "speed", "size", "magnet" }) do
        assert_text_fits(nodes["stat_" .. id .. "_caption"], tag)
      end
      local rows, occupied = {}, {}
      for _, id in ipairs({ "speed_boots", "giantize", "vacuum", "golden_bell", "mud_swamp", "protection" }) do
        local prefix = "status_" .. id
        local badge = assert(nodes[prefix .. "_badge"])
        local rect = badge:world_rect()
        assert.is_true(badge:is_effectively_visible() and badge.TouchEnabled ~= true, tag .. id)
        assert.is_true(rect.x >= card.x and rect.x + rect.w <= card.x + card.w, tag .. id)
        assert.is_true(rect.y > card.y + card.h and rect.y + rect.h <= frame.joystick.y - 12, tag .. id)
        assert.is_false(overlaps(rect, frame.scene_core), tag .. id)
        for _, other in ipairs(occupied) do assert.is_false(overlaps(rect, other), tag .. id) end
        occupied[#occupied + 1] = rect
        rows[rect.y] = (rows[rect.y] or 0) + 1
        assert_text_fits(nodes[prefix .. "_name"], tag)
        assert_text_fits(nodes[prefix .. "_time"], tag)
      end
      local row_count = 0
      for _, columns in pairs(rows) do
        assert.are.equal(3, columns, tag)
        row_count = row_count + 1
      end
      assert.are.equal(2, row_count, tag)
      assert.are.equal(count, factory.create_count)
    end
    panel:dispose()
    factory:dispose()
  end)

  it("满状态 HUD 原地切换画幅，摇杆上方留出间隔并让出蛇头前方视野", function()
    local factory, frame = FakeUiFactory.new(), UiKit.Layout.new_frame()
    local panel = UiKit.HudPanel.new(factory):Init()
    local count, nodes = factory.create_count, factory.nodes
    panel:Update(full_hud_snap())
    for _, vp in ipairs(VIEWPORTS) do
      local width, height = vp[1], vp[2]
      local tag = width .. "x" .. height
      assert.is_true(UiKit.Layout.compute_into(width, height, frame))
      assert.is_true(panel:Relayout(width, height))
      local status = nodes.hud_status_bg:world_rect()
      local clearance = frame.joystick.y - status.y - status.h
      assert.is_true(clearance >= 12, tag .. " 摇杆间隔 " .. clearance)
      local center = { x = width / 4, y = height / 5, w = width / 2, h = height * 3 / 5 }
      for _, node in ipairs({ nodes.hud_card_bg, nodes.hud_status_bg, nodes.skill_cast_button }) do
        assert.is_true(node:is_effectively_visible(), tag)
        assert.is_false(overlaps(node:world_rect(), center), tag .. " " .. node.name)
      end
      assert.is_true(nodes.status_protection_name:is_effectively_visible(), tag)
      assert_clean(factory.order, width, height, tag)
      panel:set_visible(false)
      assert.is_false(nodes.skill_cast_button:is_effectively_visible(), tag)
      assert.is_false(nodes.skill_cast_button.TouchEnabled, tag)
      panel:set_visible(true)
      assert.is_true(nodes.skill_cast_button:is_effectively_visible() and nodes.skill_cast_button.TouchEnabled, tag)
      assert.are.same(frame.skill_button, nodes.skill_cast_button:world_rect(), tag)
      assert.are.equal(count, factory.create_count)
    end
    panel:dispose()
    assert.is_false(nodes.skill_cast_button.TouchEnabled)
    factory:dispose()
    assert.are.equal(0, #factory.order)
  end)

  it("十二档画幅下每个满数据界面态都产出可见节点且零越界零重叠", function()
    for _, vp in ipairs(VIEWPORTS) do
      for _, st in ipairs(project_full_states(vp[1], vp[2])) do
        assert_clean(st.factory.order, vp[1], vp[2], st.name .. " " .. vp[1] .. "x" .. vp[2])
      end
    end
  end)

  it("复活内容在实测 1280×720 和 4:3 相机画面内避开原生购物车", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory):Init()
    panel:Update(full_revive_snap())
    for _, shot in ipairs(CART_SHOTS) do
      assert.is_true(panel:Relayout(CART_ROOT_WIDTH, shot.root_h))
      local nodes = factory.nodes
      for _, page in ipairs({ { "复活等待", 7, nodes.revive_open_shop_button }, { "永久强化", 6, nodes.revive_shop_back_button } }) do
        assert_clean(factory.order, CART_ROOT_WIDTH, shot.root_h, page[1])
        local content_count = 0
        for _, node in ipairs(factory.order) do
          if node:is_effectively_visible() then
            if node.parent == nodes.revive_modal_bg then content_count = content_count + 1 end
            if node ~= nodes.revive_modal_bg and node ~= nodes.revive_modal_mask and node ~= nodes.revive_root then
              assert_clear_of_cart(node, shot)
            end
          end
        end
        assert.are.equal(page[2], content_count, page[1])
        assert.is_true(page[3]:simulate_click())
      end
    end
    panel:dispose()
  end)

  it("HUD 在实测 1280×720 和 4:3 相机画面内避开原生购物车", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.HudPanel.new(factory):Init()
    panel:Update(full_hud_snap())
    for _, shot in ipairs(CART_SHOTS) do
      assert.is_true(panel:Relayout(CART_ROOT_WIDTH, shot.root_h))
      local card, status = factory.nodes.hud_card_bg, factory.nodes.hud_status_bg
      assert.is_true(card:is_effectively_visible())
      assert.is_true(status:is_effectively_visible())
      assert.are.equal(card:world_rect().x, status:world_rect().x, "统计卡和状态卡左对齐")
      assert_clear_of_cart(card, shot)
      assert_clear_of_cart(status, shot)
    end
    panel:dispose()
  end)

  it("永久强化入口和返回可点击，标题下显示倒计时，同行报价随金额伸缩且不挤占效果", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory):Init()
    local source, nodes = full_revive_snap(), factory.nodes
    local created = factory.create_count
    panel:Update(source)
    for _, viewport in ipairs(VIEWPORTS) do
      local width, height = viewport[1], viewport[2]
      local tag = width .. "x" .. height
      assert.is_true(panel:Relayout(width, height))
      assert_text_fits(nodes.revive_open_shop_button, tag)
      assert.is_true(nodes.revive_open_shop_button:simulate_click())
      assert_text_fits(nodes.revive_shop_title, tag)
      assert_text_fits(nodes.revive_shop_back_button, tag)
      assert_text_fits(nodes.revive_shop_countdown_caption, tag)
      assert_text_fits(nodes.revive_shop_countdown_value, tag)
      local title = nodes.revive_shop_title:world_rect()
      local countdown = nodes.revive_shop_countdown_value:world_rect()
      assert.is_true(title.y + title.h <= countdown.y and countdown.y + countdown.h < nodes.revive_shop_card:world_rect().y)
      for _, price in ipairs({ 5, 15, 1000000000, 5 }) do
        source.local_player.shop.SNAKE_BODY.price_gold_beans = price
        panel:Update(source)
        assert_clean(factory.order, width, height, tag)
        for _, id in ipairs({ "SNAKE_BODY", "SIZE", "SPEED", "MAGNET", "REVIVE_TIME_CARD" }) do
          local prefix = "revive_shop_" .. id .. "_"
          for _, key in ipairs({ "name", "level", "price", "status", "button" }) do
            assert_text_fits(nodes[prefix .. key], tag)
          end
          local amount = nodes[prefix .. "price"]
          assert.are.equal(tostring(source.local_player.shop[id].price_gold_beans), amount.Text)
          assert.is_true(amount.Size.width <= #amount.Text * amount.FontSize + 2 * UiKit.Tokens.GRID, tag)
        end
      end
      assert.is_true(nodes.revive_shop_back_button:simulate_click())
      assert.are.equal(created, factory.create_count)
    end
    panel:dispose()
    factory:dispose()
  end)

  it("复活三层决策按序显示，双卡主按钮在设计基准高 64 至 72 像素，待确认不溢字", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory):Init()
    panel:Update(full_revive_snap())
    assert.is_true(panel:begin_revive("paradise_coin", "pending"))
    local nodes, created = factory.nodes, factory.create_count
    for _, viewport in ipairs(VIEWPORTS) do
      local width, height = viewport[1], viewport[2]
      local tag = width .. "x" .. height
      assert.is_true(panel:Relayout(width, height))
      assert_clean(factory.order, width, height, tag)
      local header = nodes.revive_countdown_card:world_rect()
      local summary = nodes.revive_summary_card:world_rect()
      local hint = nodes.revive_auto_hint:world_rect()
      local shop = nodes.revive_open_shop_button:world_rect()
      assert.is_true(header.y + header.h < summary.y and hint.y + hint.h < shop.y, tag)
      for _, mode in ipairs({ "paradise_coin", "keep_revive" }) do
        local prefix = "revive_mode_" .. mode
        local card = nodes[prefix .. "_card"]:world_rect()
        local button = nodes[prefix .. "_button"]:world_rect()
        assert.is_true(summary.y + summary.h < card.y and card.y + card.h < hint.y, tag)
        assert.are.equal("待确认", nodes[prefix .. "_status"].Text)
        assert.is_false(nodes[prefix .. "_button"].TouchEnabled)
        if width >= 1920 and height >= 1080 then
          assert.is_true(button.h >= 64 and button.h <= 72, tag .. " 主按钮高度 " .. button.h)
        end
        assert.is_true(button.h >= 44, tag .. " 主按钮高度 " .. button.h)
      end
      for _, node in ipairs(factory.order) do
        if node.kind == "EUITextLabel" and node:is_effectively_visible() then assert_text_fits(node, tag) end
      end
      assert.are.equal(created, factory.create_count)
    end
    panel:dispose()
    factory:dispose()
  end)

  it("复活效果保留完整原文，窄窗内反馈不侵入底部安全带", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory):Init()
    panel:Update(full_revive_snap())
    local frame, nodes = UiKit.Layout.new_frame(), factory.nodes
    for _, viewport in ipairs(VIEWPORTS) do
      local width, height = viewport[1], viewport[2]
      local tag = width .. "x" .. height
      assert.is_true(panel:Relayout(width, height))
      assert.is_true(UiKit.Layout.compute_into(width, height, frame))
      assert_text_fits(nodes.revive_countdown_effect, tag)
      assert.is_true(nodes.revive_open_shop_button:simulate_click())
      for _, id in ipairs({ "SNAKE_BODY", "SIZE", "SPEED", "MAGNET", "REVIVE_TIME_CARD" }) do
        assert_text_fits(nodes["revive_shop_" .. id .. "_name"], tag)
        assert_text_fits(nodes["revive_shop_" .. id .. "_status"], tag)
      end
      assert.is_true(nodes.revive_shop_back_button:simulate_click())
      assert.are.equal(2, #panel:view().modes)
      for _, mode in ipairs(panel:view().modes) do
        local effect = nodes["revive_mode_" .. mode.id .. "_effect"]
        assert.are.equal(mode.effect_text, (effect.Text:gsub("\n", "")))
        assert_text_fits(effect, tag)
      end
      local feedback = nodes.revive_feedback_text:world_rect()
      assert.is_true(feedback.y + feedback.h <= height - frame.bottom_margin, tag)
    end
    panel:dispose()
    factory:dispose()
  end)

  it("SE 竖屏复活双卡和商城往返按钮在 450×800 相机下至少高 44 像素", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory):Init()
    panel:Update(full_revive_snap())
    local nodes = factory.nodes
    assert.is_true(panel:Relayout(1920, 3414))
    local function check_button(node)
      local pixels = node:world_rect().h * 800 / 3414
      assert.is_true(pixels >= 44, node.name .. " 相机高度 " .. pixels)
    end
    assert_clean(factory.order, 1920, 3414, "竖屏复活")
    check_button(nodes.revive_mode_keep_revive_button)
    check_button(nodes.revive_mode_paradise_coin_button)
    check_button(nodes.revive_open_shop_button)
    local function font_of(node) return node._label ~= nil and node._label.FontSize or node.FontSize end
    local price_font = font_of(nodes.revive_mode_keep_revive_price)
    local effect_font = font_of(nodes.revive_mode_keep_revive_effect)
    assert.are.equal(UiKit.Tokens.FONT_SIZE.TITLE * 2, price_font, "竖屏价格取受控字阶放大档")
    assert.are.equal(UiKit.Tokens.FONT_SIZE.HEADING * 2, effect_font, "竖屏效果说明取受控字阶放大档")
    assert.is_true(price_font * 450 / 1920 >= 16, "竖屏价格等效字号 " .. price_font * 450 / 1920)
    assert.is_true(effect_font * 450 / 1920 >= 14, "竖屏效果等效字号 " .. effect_font * 450 / 1920)
    assert.are.equal("立即复活，保留本局成长与持有技能", (nodes.revive_mode_keep_revive_effect.Text:gsub("\n", "")))
    assert.are.equal("立即复活，重置本局成长与持有技能", (nodes.revive_mode_paradise_coin_effect.Text:gsub("\n", "")))
    assert.is_truthy(nodes.revive_mode_keep_revive_effect.Text:find("保留", 1, true))
    assert.is_truthy(nodes.revive_mode_paradise_coin_effect.Text:find("重置", 1, true))
    assert.is_true(nodes.revive_open_shop_button:simulate_click())
    assert_clean(factory.order, 1920, 3414, "竖屏商城")
    check_button(nodes.revive_shop_back_button)
    panel:dispose()
    factory:dispose()
  end)

  it("平板复活内容自顶向下分配剩余空间，不在反馈下方空出整块屏幕", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory):Init()
    panel:Update(full_revive_snap())
    for _, height in ipairs({ 1440, 1441 }) do
      assert.is_true(panel:Relayout(1920, height))
      local feedback = factory.nodes.revive_feedback_text:world_rect()
      local bottom = height - feedback.y - feedback.h
      assert.is_true(bottom >= 40 and bottom <= height * 0.15, "底部空白 " .. bottom)
    end
    panel:dispose()
    factory:dispose()
  end)

  it("复活等待跨十二档画幅原地重排，七组图标与完整金额均在安全区内", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory):Init()
    local created = factory.create_count
    local source = full_revive_snap()
    source.local_player.shop.SNAKE_BODY.price_gold_beans = 1000000000 -- 协议允许的最大报价
    panel:Update(source)
    for _, viewport in ipairs(VIEWPORTS) do
      local sw, sh = viewport[1], viewport[2]
      local frame = UiKit.Layout.new_frame()
      assert.is_true(UiKit.Layout.compute_into(sw, sh, frame))
      panel:Relayout(sw, sh)
      assert.are.equal(created, factory.create_count)
      local nodes = factory.nodes
      local countdown = nodes.revive_countdown_card:world_rect()
      local title = nodes.revive_shop_title:world_rect()
      local shop = nodes.revive_shop_card:world_rect()
      local feedback = nodes.revive_feedback_text:world_rect()
      assert.is_true(countdown.y == frame.modal_top and title.y == frame.modal_top and title.y + title.h < shop.y)
      for _, rect in ipairs({ countdown, title, shop, feedback }) do
        assert.are.equal(rect.x, sw - rect.x - rect.w, sw .. "x" .. sh .. " 左右安全边距对称")
        assert.is_true(rect.x >= frame.margin, sw .. "x" .. sh)
      end
      local left_card = nodes.revive_mode_paradise_coin_card:world_rect()
      local right_card = nodes.revive_mode_keep_revive_card:world_rect()
      assert.are.equal(left_card.x, countdown.x, sw .. "x" .. sh .. " 左 revive 卡与内容左缘对齐")
      assert.is_true(right_card.x + right_card.w <= countdown.x + countdown.w
        and countdown.x + countdown.w - (right_card.x + right_card.w) < UiKit.Tokens.GRID,
        sw .. "x" .. sh .. " 右 revive 卡贴合内容右缘且保留栅格余量")
      for _, card in ipairs({ left_card, right_card }) do
        assert.are.equal(0, card.x % UiKit.Tokens.GRID, sw .. "x" .. sh .. " revive 卡起点 4px 栅格")
        assert.are.equal(0, card.w % UiKit.Tokens.GRID, sw .. "x" .. sh .. " revive 卡宽 4px 栅格")
      end
      assert.are.equal(0, (right_card.x - (left_card.x + left_card.w)) % UiKit.Tokens.GRID,
        sw .. "x" .. sh .. " revive 卡间距 4px 栅格")
      assert.are.equal("1000000000", nodes.revive_shop_SNAKE_BODY_price.Text)
      local count = 0
      for _, icon in ipairs(factory.order) do
        local name = icon.name:match("^(revive_.*_price)_icon$")
        if name then
          count = count + 1
          local price = assert(nodes[name])
          local tag = name .. " " .. sw .. "x" .. sh
          if name:match("^revive_shop_") and nodes.revive_open_shop_button.Visible then
            assert.is_true(nodes.revive_open_shop_button:simulate_click())
          end
          assert.is_true(icon:is_effectively_visible() and price:is_effectively_visible(), tag)
          local image, amount = icon:world_rect(), price:world_rect()
          assert.are.equal(image.w, image.h, tag)
          assert.are.equal(0, image.w % UiKit.Tokens.GRID, tag)
          assert.is_true(image.w >= price.FontSize, tag)
          assert.are.equal(image.y + image.h / 2, amount.y + amount.h / 2, tag)
          assert.is_true(image.x + image.w < amount.x, tag)
          assert.matches("^%d+$", price.Text, tag)
          assert.is_true(amount.w >= #price.Text * price.FontSize and amount.h >= price.FontSize, tag .. " 金额可能截断")
          local card = icon.parent:world_rect()
          for _, rect in ipairs({ image, amount }) do
            assert.is_true(rect.x >= card.x and rect.x + rect.w <= card.x + card.w
              and rect.y >= card.y and rect.y + rect.h <= card.y + card.h, tag)
            assert.is_true(rect.x >= frame.margin and rect.x + rect.w <= sw - frame.margin
              and rect.y >= frame.modal_top and rect.y + rect.h <= sh - frame.bottom_margin, tag)
          end
        end
      end
      assert.are.equal(7, count)
      assert.is_true(nodes.revive_shop_back_button:simulate_click())
    end
    panel:dispose()
  end)

  it("960×540 短视口完整装入安全带，保留全部字段、10 位报价与受控字阶下限", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory):Init()
    local source = full_revive_snap()
    source.local_player.shop.SNAKE_BODY.price_gold_beans = 1000000000
    panel:Update(source)
    assert.is_true(panel:Relayout(960, 540))
    assert_clean(factory.order, 960, 540, "960x540 复活等待")
    local frame = UiKit.Layout.new_revive_frame()
    assert.is_true(UiKit.Layout.compute_revive_into(960, 540, frame))
    local vf, nodes, lowest = frame.viewport, factory.nodes, frame.viewport.modal_top
    local safe_bottom = 540 - vf.bottom_margin
    assert.is_true(safe_bottom == vf.modal_top + vf.modal_avail_height)
    for _, node in ipairs(factory.order) do
      if node:is_effectively_visible() and node ~= nodes.revive_root
        and node ~= nodes.revive_modal_mask and node ~= nodes.revive_modal_bg
      then
        local r = node:world_rect()
        assert.is_true(r.y >= vf.modal_top - 0.001, node.name .. " 越过顶栏安全线")
        assert.is_true(r.y + r.h <= safe_bottom + 0.001, node.name .. " 越过底部安全线")
        if r.y + r.h > lowest then lowest = r.y + r.h end
      end
    end
    assert.is_true(lowest <= safe_bottom and nodes.revive_feedback_text:is_effectively_visible())
    local fonts = {
      { "revive_countdown_caption", 22 }, { "revive_shop_title", 22 },
      { "revive_shop_SNAKE_BODY_name", 18 }, { "revive_shop_SNAKE_BODY_price", 18 },
      { "revive_shop_SNAKE_BODY_level", 18 }, { "revive_mode_keep_revive_price", 18 },
      { "revive_countdown_effect", 16 }, { "revive_feedback_text", 16 },
      { "revive_death_cause", 22 }, { "revive_mode_paradise_coin_status", 16 },
      { "revive_shop_SNAKE_BODY_button", 18 }, { "revive_mode_keep_revive_button", 18 },
    }
    for _, f in ipairs(fonts) do
      local node = assert(nodes[f[1]], f[1])
      local actual = node._label ~= nil and node._label.FontSize or node.FontSize
      assert.are.equal(f[2], actual, f[1] .. " 字阶")
      assert.is_true(actual >= UiKit.Layout.MIN_FONT_SIZE, f[1] .. " 字号下限")
    end
    local price = nodes.revive_shop_SNAKE_BODY_price
    local amount = price:world_rect()
    assert.are.equal("1000000000", price.Text)
    assert.is_true(amount.w >= #price.Text * price.FontSize and amount.h >= price.FontSize)
    local icons = 0
    for _, node in ipairs(factory.order) do
      local name = node.name:match("^(revive_.*_price)_icon$")
      if name then
        icons = icons + 1
        local p = assert(nodes[name])
        if name:match("^revive_shop_") and nodes.revive_open_shop_button.Visible then
          assert.is_true(nodes.revive_open_shop_button:simulate_click())
          assert_clean(factory.order, 960, 540, "960x540 永久强化")
        end
        assert.is_true(node:is_effectively_visible() and p:is_effectively_visible(), name)
        local ir, pr = node:world_rect(), p:world_rect()
        assert.is_true(pr.w >= #p.Text * p.FontSize, name .. " 短视口金额截断")
        assert.is_true(ir.x >= vf.margin and pr.x + pr.w <= 960 - vf.margin, name)
      end
    end
    assert.are.equal(7, icons)
    local left = nodes.revive_mode_paradise_coin_card:world_rect()
    local right = nodes.revive_mode_keep_revive_card:world_rect()
    assert.are.equal(0, left.x % UiKit.Tokens.GRID)
    assert.are.equal(0, left.w % UiKit.Tokens.GRID)
    assert.are.equal(0, right.x % UiKit.Tokens.GRID)
    assert.are.equal(0, right.w % UiKit.Tokens.GRID)
    panel:dispose()
  end)

  it("十二档画幅下减时卡 98/99 与 99/99 等级文案零截断零重叠，满级按钮禁用触控", function()
    for _, vp in ipairs(VIEWPORTS) do
      local sw, sh = vp[1], vp[2]
      for _, st in ipairs({
        { level = 98, maxed = false, text = "98/99", btn_text = "购买" },
        { level = 99, maxed = true, text = "99/99", btn_text = "已满级" },
      }) do
        local f = FakeUiFactory.new()
        local p = UiKit.RevivePanel.new(f):Init()
        assert.are.equal("0/99", p:view().shop_by_id.REVIVE_TIME_CARD.level_text)
        p:Update(revive_shop_snap(st.level, 99, st.maxed))
        assert.is_true(p:Relayout(sw, sh))
        assert.is_true(f.nodes.revive_open_shop_button:simulate_click())
        local tag = sw .. "x" .. sh .. " " .. st.text
        assert_clean(f.order, sw, sh, tag)
        local lvl, btn = f.nodes.revive_shop_REVIVE_TIME_CARD_level, f.nodes.revive_shop_REVIVE_TIME_CARD_button
        assert.are.equal(st.text, lvl.Text, tag)
        assert.is_true(lvl:world_rect().w >= #st.text * lvl.FontSize, tag .. " 等级文案截断")
        assert.are.equal(st.btn_text, btn._label.Text, tag)
        assert.are.equal(not st.maxed, btn.TouchEnabled, tag)
        p:dispose()
      end
    end
  end)

  it("选色长名称保留两侧留白，蛇体预览、引导与强化入口原地重排互不遮挡", function()
    local factory = FakeUiFactory.new()
    local frame = UiKit.Layout.new_frame()
    factory.layout_frame = frame
    local panel = UiKit.ColorPanel.new(factory, { palette = ArenaViewApi.Config.PALETTE }):Init()
    panel:Update(nil)
    local count, nodes = factory.create_count, factory.nodes
    for _, vp in ipairs({ { 844, 390 }, table.unpack(VIEWPORTS) }) do
      local tag = vp[1] .. "x" .. vp[2]
      assert.is_true(panel:Relayout(vp[1], vp[2]))
      local toggle = nodes.color_open_shop_button:world_rect()
      assert.is_nil(nodes.color_btn_settings)
      assert.are.same(frame.shop_toggle, toggle)
      assert.is_true(toggle.x + toggle.w < frame.leaderboard_toggle.x, tag)
      for _, zone in ipairs({ frame.core_top_left, frame.core_top_right, frame.leaderboard_toggle,
        nodes.color_modal_bg:world_rect() }) do
        assert.is_false(overlaps(toggle, zone), tag .. " 选色强化入口")
      end
      assert.are.equal("莓果紫红", nodes.color_10_button._label.Text)
      local preview = {}
      for part = 1, 5 do
        local segment = assert(nodes["color_preview_" .. part], tag)
        assert.is_true(segment:is_effectively_visible() and not segment.TouchEnabled, tag)
        local bounds = segment:world_rect()
        assert.are.equal(bounds.w, bounds.h, tag)
        assert.is_false(overlaps(bounds, nodes.color_status:world_rect()), tag)
        assert.is_false(overlaps(bounds, nodes.color_open_shop_button:world_rect()), tag)
        preview[part] = bounds
      end
      for index = 1, 12 do
        local button = nodes["color_" .. index .. "_button"]
        assert_text_fits(button, tag, 8)
        assert.is_true(button.TouchEnabled, tag)
        local card = nodes["color_" .. index .. "_card"]:world_rect()
        for _, bounds in ipairs(preview) do assert.is_false(overlaps(card, bounds), tag) end
        assert.is_false(overlaps(card, nodes.color_open_shop_button:world_rect()), tag)
      end
      assert_text_fits(nodes.color_hint, tag)
      assert_text_fits(nodes.color_status, tag)
      assert_text_fits(nodes.color_open_shop_button, tag, 8)
      assert.are.equal(count, factory.create_count)
    end
    panel:dispose()
    factory:dispose()
  end)

  it("战斗 HUD 与展开榜单避让 Blade100 上线双栏及贪吃蛇截图红框，贴近可用上沿", function()
    local layout = UiKit.Layout
    local frame, grid, board = layout.new_frame(), layout.new_leaderboard_grid(), layout.new_rect()
    assert.is_true(layout.compute_into(1920, 1080, frame))
    layout.leaderboard_grid(frame, grid, board, true)
    assert.are.equal(frame.content_right, layout.rect_right(board))
    assert.are.equal(layout.rect_right(frame.shop_toggle) + 12, frame.leaderboard_toggle.x)
    assert.are.equal(layout.rect_right(board), layout.rect_right(frame.leaderboard_toggle))
    assert.are.equal(24, frame.hud_card.y)
    assert.are.equal(24, frame.leaderboard_toggle.y)
    local controls = {
      { "榜单入口", frame.leaderboard_toggle }, { "战斗榜", board }, { "成长卡", frame.hud_card },
      { "徽章", frame.hud_status }, { "永久强化", frame.shop_toggle }, { "GM", frame.gm_toggle },
    }
    -- 独立按截图像素核对。贪吃蛇原图 1045×607，游戏画面从 (3,14) 起算。
    for _, shot in ipairs({
      { w = 1345, h = 757, left = { x = 30, y = 46, w = 70, h = 249 }, right = { x = 1235, y = 48, w = 87, h = 358 } },
      { w = 1040, h = 585, left = { x = 14, y = 31, w = 66, h = 284 }, right = { x = 979, y = 30, w = 48, h = 214 } },
    }) do
      local sx, sy = shot.w / 1920, shot.h / 1080
      for _, control in ipairs(controls) do
        local name, rect = control[1], control[2]
        local pixels = { x = rect.x * sx, y = rect.y * sy, w = rect.w * sx, h = rect.h * sy }
        local tag = shot.w .. " " .. name
        assert.is_false(overlaps(pixels, shot.left), tag .. " 侵入返回或购物车栏")
        assert.is_false(overlaps(pixels, shot.right), tag .. " 侵入语音或表情栏")
      end
      assert.is_true(layout.rect_right(frame.leaderboard_toggle) * sx <= shot.right.x)
    end
  end)

  it("矮屏与竖屏战斗榜至少显示一整行，极限个人名次和累计值不截字", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.LeaderboardPanel.new(factory):Init()
    local nodes, message = factory.nodes, full_lb_msg("kills", 2)
    message.self_entry = { ranked = true, rank = 1000000, value = 1000000000 }
    panel:set_battle(true)
    panel:apply_message(message)
    for _, viewport in ipairs({ { 844, 390 }, { 720, 1280 }, { 960, 540 }, { 800, 480 }, { 1920, 1080 } }) do
      local width, height = viewport[1], viewport[2]
      assert.is_true(panel:Relayout(width, height))
      local tag = width .. "x" .. height
      local narrow = width == 844 or width == 800 or width == 960
      local rank_label = narrow and "我的名次\n1000000" or width == 720 and "名次 1000000" or "我的名次 1000000"
      assert.are.equal(rank_label, nodes.leaderboard_self_rank.Text, tag)
      assert.are.equal(narrow and "10亿" or "1000000000", nodes.leaderboard_self_value.Text, tag)
      assert.is_true(nodes.leaderboard_list:world_rect().h >= nodes.leaderboard_row_1_rank:world_rect().h, tag)
      assert_text_fits(nodes.leaderboard_self_rank, tag)
      assert_text_fits(nodes.leaderboard_self_value, tag)
      assert_clean(factory.order, width, height, tag)
    end
    panel:dispose()
    factory:dispose()
  end)

  local function assert_battle_clear(frame, nodes, modal, tag)
    local w, h = frame.width, frame.height
    local center = { x = w / 4, y = h / 5, w = w / 2, h = h * 3 / 5 }
    -- 上线两张图片各自按有效宽度换算，独立于布局内部的取整和留白。
    local left = { x = 14 * w / 1040, y = 31 * w / 1040, w = 66 * w / 1040, h = 284 * w / 1040 }
    local right = { x = 1235 * w / 1345, y = 48 * w / 1345, w = 87 * w / 1345, h = 358 * w / 1345 }
    local function check(name, rect)
      assert.is_false(overlaps(left, rect) or overlaps(right, rect), tag .. name .. " 侵入系统栏")
      assert.is_false(overlaps(center, rect), tag .. name .. " 侵入中央视野")
    end
    for _, key in ipairs({ "joystick", "leaderboard_toggle", "gm_toggle", "shop_toggle", "combat_banner" }) do
      check(key, frame[key])
    end
    for _, key in ipairs({ "hud_card_bg", "hud_status_bg", "skill_cast_button", "skill_cast_badge" }) do
      check(key, nodes[key]:world_rect())
    end
    check("战斗榜", modal)
    assert.is_false(overlaps(modal, frame.combat_banner), tag .. "榜单挡住通知")
    assert.is_true(frame.combat_banner.y + frame.combat_banner.h <= h / 5, tag .. "通知应在上沿")
    assert.is_true(frame.shop_toggle.x >= w / 2 and frame.shop_toggle.y < h / 5, tag .. "商城应在右上")
    assert.is_true(frame.leaderboard_toggle.x >= w / 2 and frame.leaderboard_toggle.y < h / 5, tag .. "榜单应在右上")
  end

  it("支持画幅与系统栏临界宽度下默认操控与战斗榜避让中央战场", function()
    local layout = UiKit.Layout
    local viewports = { { 844, 390 }, { 800, 400 }, { 808, 456 }, { 1184, 493 }, table.unpack(VIEWPORTS) }
    local hud_factory, board_factory = FakeUiFactory.new(), FakeUiFactory.new()
    local frame = layout.new_frame()
    hud_factory.layout_frame, board_factory.layout_frame = frame, frame
    local hud = UiKit.HudPanel.new(hud_factory):Init()
    local board = UiKit.LeaderboardPanel.new(board_factory):Init()
    local snap, message = full_hud_snap(), full_lb_msg("kills", 2)
    snap.snakes[1].held_skill = "DisguiseMine"
    message.self_entry = { ranked = true, rank = 1000000, value = 1000000000 }
    hud:Update(snap)
    board:set_battle(true)
    board:apply_message(message)
    local hud_created, board_created = hud_factory.create_count, board_factory.create_count
    for _, viewport in ipairs(viewports) do
      local width, height = viewport[1], viewport[2]
      assert.is_true(hud:Relayout(width, height))
      assert.is_true(board:Relayout(width, height))
      local tag = string.format("%dx%d ", width, height)
      local button = hud_factory.nodes.skill_cast_button:world_rect()
      assert.are.equal(true, hud_factory.nodes.skill_cast_badge:is_effectively_visible(), tag)
      assert.are.equal(true, hud_factory.nodes.skill_cast_caption:is_effectively_visible(), tag)
      local bn = board_factory.nodes
      local modal = bn.leaderboard_modal_bg:world_rect()
      assert_battle_clear(frame, hud_factory.nodes, modal, tag)
      local list = bn.leaderboard_list:world_rect()
      local first = bn.leaderboard_row_1_rank:world_rect()
      local second = bn.leaderboard_row_2_rank:world_rect()
      assert.is_true(second.y > first.y and list.h >= second.y - first.y, tag .. "至少一整行")
      assert.is_true(list.y + list.h <= bn.leaderboard_self:world_rect().y, tag .. "个人行须在滚动区外")
      assert_text_fits(bn.leaderboard_self_rank, tag)
      assert_text_fits(bn.leaderboard_self_value, tag)
      for _, zone in ipairs({
        frame.scene_core, frame.joystick, button, frame.hud_card, frame.hud_status, frame.gm_toggle,
        frame.shop_toggle, frame.core_top_left, frame.core_top_right,
      }) do
        assert.is_false(overlaps(modal, zone), tag .. "战斗榜侵占安全区")
      end
      assert.is_false(overlaps(modal, hud_factory.nodes.skill_cast_badge:world_rect()), tag .. "战斗榜侵占名签")
      assert.are.equal(hud_created, hud_factory.create_count)
      assert.are.equal(board_created, board_factory.create_count)
    end
    board:dispose()
    hud:dispose()
    board_factory:dispose()
    hud_factory:dispose()
  end)

  it("十二档画幅下四榜选择零越界零重叠且保持节点句柄", function()
    for _, vp in ipairs(VIEWPORTS) do
      local sw, sh, f = vp[1], vp[2], FakeUiFactory.new()
      local p = UiKit.LeaderboardPanel.new(f):Init()
      p:Relayout(sw, sh)
      p:apply_message(full_lb_msg(Protocol.LEADERBOARD_BOARDS.KILLS, 1))
      p:apply_message(full_lb_msg(Protocol.LEADERBOARD_BOARDS.REVIVES, 1))
      local count, handles, n = f.create_count, {}, f.nodes
      for i, nd in ipairs(f.order) do handles[i] = nd end
      for _, b in ipairs({ "kills", "revives", "contribution", "coins" }) do
        local platform = b == "contribution" or b == "coins"
        local button = n[(platform and "leaderboard_platform_" or "leaderboard_tab_") .. b]
        assert.is_true(button:simulate_click())
        local tag = sw .. "x" .. sh
        assert_text_fits(button, tag, 8)
        assert_text_fits(n.leaderboard_title, tag)
        assert_text_fits(n.leaderboard_close, tag)
        assert_clean(f.order, sw, sh, b)
        assert.are.equal(b, p:view().selected_board)
        assert.are.equal(not platform, n.leaderboard_podium_1.Visible)
        assert.are.equal(not platform, n.leaderboard_list.Visible)
        assert.are.equal(count, f.create_count)
        for i, nd in ipairs(handles) do assert.are.equal(nd, f.order[i]) end
      end
      p:set_battle(true)
      local frame = UiKit.Layout.new_frame()
      assert.is_true(UiKit.Layout.compute_into(sw, sh, frame))
      local rect = n.leaderboard_modal_bg:world_rect()
      assert.is_false(n.leaderboard_modal_mask.Visible)
      assert.is_false(n.leaderboard_platform_coins.Visible or n.leaderboard_platform_contribution.Visible)
      for _, key in ipairs({ "scene_core", "joystick", "skill_button", "skill_button_caption", "core_top_right", "core_top_left" }) do
        assert.is_false(overlaps(rect, frame[key]), key .. " " .. sw .. "x" .. sh)
      end
      assert.is_true(rect.y + rect.h + 4 <= frame.skill_button_caption.y, "浮层须在技能名签上方留空 " .. sw .. "x" .. sh)
      assert.is_true(rect.w <= sw * 0.36 and rect.h <= sh * 0.47)
      if sw == 1920 and sh == 1080 then
        H.assert_fields(rect, { x = 1440, y = 24, w = 312, h = 504 })
      end
      assert.is_true(n.leaderboard_list:world_rect().h >= n.leaderboard_row_1_rank:world_rect().h)
      local tab_pad = sw == 800 and 2 or 8
      assert_text_fits(n.leaderboard_tab_kills, "人屠榜", tab_pad)
      assert_text_fits(n.leaderboard_tab_revives, "复活榜", tab_pad)
      assert_clean(f.order, sw, sh, "战斗榜")
      assert.are.equal(count, f.create_count)
      p:dispose()
      f:dispose()
      for _, nd in ipairs(handles) do assert.is_true(nd.disposed) end
      assert.are.equal(0, #f.order)
    end
  end)

  it("十二档画幅下 GM 五个页签留足文字边距、零重叠零越界且同一时刻只有一页可见", function()
    for _, vp in ipairs(VIEWPORTS) do
      local sw, sh, f = vp[1], vp[2], FakeUiFactory.new()
      local gm = UiKit.GmPanel.new(f):Init()
      gm:Relayout(sw, sh)
      gm:Update(full_hud_snap())
      gm:set_mode(true, false)
      assert.is_true(f.nodes.gm_toggle:simulate_click())
      for _, tab_id in ipairs(GM_TAB_IDS) do
        local tab = f.nodes["gm_tab_" .. tab_id]
        assert.is_true(tab:simulate_click())
        local label, active = "GM " .. tab_id .. " " .. sw .. "x" .. sh, 0
        assert_text_fits(tab, label, 8)
        assert_clean(f.order, sw, sh, label)
        for _, other in ipairs(GM_TAB_IDS) do
          local page = f.nodes["gm_page_" .. other]
          if page ~= nil and page:is_effectively_visible() then active = active + 1 end
        end
        assert.are.equal(1, active, label)
      end
      gm:dispose()
      f:dispose()
    end
  end)

  it("统一手位在十三档视口原地重排，名签与操作区互不侵占", function()
    local layout = UiKit.Layout
    local function check(frame, nodes, tag)
      local areas = {
        joystick = frame.joystick, button = nodes.skill_cast_button:world_rect(),
        caption = nodes.skill_cast_badge:world_rect(), shop = frame.shop_toggle,
        gm = frame.gm_toggle, board = frame.leaderboard_toggle, banner = frame.combat_banner, scene = frame.scene_core,
      }
      assert.are.same(frame.skill_button, areas.button)
      assert.are.same(frame.skill_button_caption, areas.caption)
      assert.is_true(areas.button.x > areas.joystick.x)
      assert.is_true(areas.button.w >= 120 and areas.button.w == areas.button.h)
      assert_text_fits(nodes.skill_cast_caption, tag, 12)
      for key, rect in pairs(areas) do
        assert.is_true(rect.x >= frame.margin and layout.rect_right(rect) <= frame.width - frame.margin
          and rect.y >= 0 and layout.rect_bottom(rect) <= frame.height - frame.bottom_margin, tag .. key)
        for other, box in pairs(areas) do
          if key ~= other then assert.is_false(overlaps(rect, box), tag .. key .. "/" .. other) end
        end
        for _, zone in ipairs({ frame.core_top_left, frame.core_top_right, frame.hud_status, frame.hud_card }) do
          assert.is_false(overlaps(rect, zone), tag .. key .. " 侵入原生区或成长卡")
        end
      end
      local badges = nodes.hud_status_bg:world_rect()
      local last = nodes.status_protection_badge:world_rect()
      assert.are.equal(layout.rect_bottom(badges), layout.rect_bottom(last))
      assert.is_true(layout.rect_bottom(badges) + 12 <= areas.joystick.y, tag .. " 徽章净距")
      assert_text_fits(nodes.status_protection_name, tag)
      assert_text_fits(nodes.status_speed_boots_time, tag)
      for _, rect in ipairs({ areas.joystick, areas.button, areas.caption }) do
        assert.is_false(overlaps(frame.gm_drawer, rect), tag .. " GM 侵入操作区")
      end
    end
    local frame = layout.new_frame()
    local factory = FakeUiFactory.new()
    factory.layout_frame = frame
    local hud = UiKit.HudPanel.new(factory):Init()
    local count = factory.create_count
    hud:Update(full_hud_snap())
    for _, viewport in ipairs({ { 844, 390 }, table.unpack(VIEWPORTS) }) do
      assert.is_true(hud:Relayout(viewport[1], viewport[2]))
      check(frame, factory.nodes, viewport[1] .. "×" .. viewport[2])
      assert.are.equal(count, factory.create_count)
    end
    hud:dispose()
    factory:dispose()
  end)

  it("战斗商城在右半屏原地重排，五行可读，避开系统栏、菜单、摇杆与技能键", function()
    local factory, frame = FakeUiFactory.new(), UiKit.Layout.new_frame()
    factory.layout_frame = frame
    local panel = UiKit.RevivePanel.new(factory):Init()
    local source, nodes, count = full_revive_snap(), factory.nodes, factory.create_count
    source.local_player.revive = nil
    source.local_player.shop.MAGNET.price_gold_beans = 20
    panel:Update(source)
    assert.is_true(panel:open_battle_shop())
    for _, vp in ipairs({ { 844, 390 }, { 1920, 3414 }, table.unpack(VIEWPORTS) }) do
      local w, h = vp[1], vp[2]
      local tag = w .. "×" .. h
      assert.is_true(panel:Relayout(w, h))
      local bg = nodes.revive_modal_bg:world_rect()
      assert.is_false(nodes.revive_modal_mask:is_effectively_visible())
      assert.is_true(bg.x >= w / 2 and bg.x + bg.w <= w and bg.w >= w * 0.38, tag)
      for _, zone in ipairs({ frame.core_top_right, frame.shop_toggle, frame.leaderboard_toggle,
        frame.joystick, frame.skill_button, frame.skill_button_caption, frame.hud_card, frame.hud_status }) do
        assert.is_false(overlaps(bg, zone), tag)
      end
      assert_text_fits(nodes.revive_shop_back_button, tag)
      assert_text_fits(nodes.revive_feedback_text, tag)
      local feedback = nodes.revive_feedback_text:world_rect()
      local card = nodes.revive_shop_card:world_rect()
      assert.is_true(feedback.y + feedback.h <= card.y, tag .. " 生效说明须在底板上部")
      assert.is_false(overlaps(feedback, nodes.revive_shop_back_button:world_rect()), tag)
      if w == 1920 and h == 3414 then
        assert.are.equal(UiKit.Tokens.FONT_SIZE.CAPTION * 2, nodes.revive_shop_SIZE_name.FontSize)
        assert.are.equal(UiKit.Tokens.FONT_SIZE.BUTTON * 2, frame.menu_font)
        assert.is_true(nodes.revive_shop_back_button:world_rect().h >= 224, "竖屏关闭键按屏高放大")
      end
      local bottom = 0
      for _, id in ipairs({ "SNAKE_BODY", "SIZE", "SPEED", "MAGNET", "REVIVE_TIME_CARD" }) do
        local prefix = "revive_shop_" .. id .. "_"
        local button = nodes[prefix .. "button"]
        local box = button:world_rect()
        assert.is_true(button.TouchEnabled and box.y >= bottom and box.y + box.h <= bg.y + bg.h, tag)
        bottom = box.y + box.h
        for _, key in ipairs({ "name", "status", "level", "price", "button" }) do
          assert_text_fits(nodes[prefix .. key], tag)
        end
      end
      local price = nodes.revive_shop_MAGNET_price
      for _, amount in ipairs({ 5, 1000000000, 20 }) do
        source.local_player.shop.MAGNET.price_gold_beans = amount
        panel:Update(source)
        assert.are.equal(tostring(amount), price.Text)
        assert.is_true(price.Size.width >= #price.Text * price.FontSize * 0.6, tag .. " 金豆报价截断")
        local row = nodes.revive_shop_MAGNET_button:world_rect()
        assert.is_false(overlaps(price:world_rect(), row), tag .. " 金豆报价侵入购买键")
        assert_text_fits(nodes.revive_shop_MAGNET_name, tag)
      end
      assert.are.equal(count, factory.create_count)
    end
    panel:dispose()
  end)

  it("布局计算覆盖十二档视口，各热区零越界且互不重叠", function()
    local frame = UiKit.Layout.new_frame()
    local expected_geom = {
      ["1920x1080"] = {
        1, 204, { x = 152, y = 24, w = 328, h = 100 }, { x = 48, y = 896, w = 160, h = 160 }, 492,
      },
      ["2402x1080"] = {
        1, 204, { x = 188, y = 24, w = 348, h = 100 }, { x = 108, y = 884, w = 160, h = 160 }, 548,
      },
      ["720x1280"] = {
        0.55, 236, { x = 60, y = 56, w = 200, h = 56 }, { x = 20, y = 1148, w = 120, h = 120 }, 268,
      },
    }
    local zones = {
      "hud_card", "hud_status", "leaderboard_toggle",
      "joystick", "skill_button", "gm_drawer", "gm_toggle", "scene_core", "combat_banner",
    }
    for _, vp in ipairs(VIEWPORTS) do
      assert.is_true(UiKit.Layout.compute_into(vp[1], vp[2], frame))
      local exp = expected_geom[vp[1] .. "x" .. vp[2]]
      if exp ~= nil then
        H.assert_fields(frame, { scale = exp[1], modal_top = exp[2] })
        H.assert_fields(frame.hud_card, exp[3])
        H.assert_fields(frame.joystick, exp[4])
        assert.are.equal(exp[5], frame.gm_drawer.x, "GM 抽屉锚定 HUD 右侧")
        assert.are.equal(exp[5], frame.gm_toggle.x, "GM 入口锚定 HUD 右侧")
      end
      for _, key in ipairs(zones) do
        local r = frame[key]
        assert.is_true(r.w > 0 and r.h > 0 and r.x >= 0 and r.y >= 0 and r.x + r.w <= vp[1] and r.y + r.h <= vp[2], key)
      end
      assert.is_false(overlaps(frame.gm_drawer, frame.joystick), "GM 抽屉与摇杆热区重叠")
      assert.is_false(overlaps(frame.gm_drawer, frame.skill_button), "GM 抽屉与右下技能按钮区重叠")
      assert.is_false(overlaps(frame.gm_drawer, frame.hud_card), "GM 抽屉与 HUD 热区重叠")
      assert.is_false(overlaps(frame.gm_drawer, frame.hud_status), "GM 抽屉与状态卡重叠")
      assert.is_false(overlaps(frame.gm_drawer, frame.leaderboard_toggle), "GM 抽屉与榜单开关重叠")
      for _, key in ipairs({ "hud_card", "hud_status", "leaderboard_toggle", "gm_toggle", "joystick", "skill_button" }) do
        assert.is_false(overlaps(frame.scene_core, frame[key]), key .. " 遮挡前方视野")
        assert.is_false(overlaps(frame.combat_banner, frame[key]), key .. " 与通知重叠")
      end
      assert.is_false(overlaps(frame.combat_banner, frame.scene_core), "战斗通知遮挡前方视野")
      assert.is_false(overlaps(frame.skill_button, frame.joystick), "右下技能按钮区与摇杆热区重叠")
      assert.is_false(overlaps(frame.skill_button, frame.leaderboard_toggle), "右下技能按钮区与榜单开关重叠")
      assert.are.equal(frame.skill_button.w, frame.skill_button.h, "右下技能按钮区等比")
    end
  end)

  it("引擎左下原点换算与 bootstrap.lua 换算规则一致，且 dispose 后零残留", function()
    local sw, sh = 1920, 1080
    for _, st in ipairs(project_full_states(sw, sh)) do
      local nodes_before = {}
      for i, nd in ipairs(st.factory.order) do
        nodes_before[i] = nd
        local w, e = nd:world_rect(), nd:engine_rect(sh)
        assert.is_true(w.x == e.x and sh - w.y - w.h == e.y and e.y >= -0.5 and e.y + e.h <= sh + 0.5, nd.name)
      end
      assert.is_true(#nodes_before > 0, st.name)
      assert.is_true(st.factory:dispose())
      for _, nd in ipairs(nodes_before) do
        assert.is_true(nd.disposed, nd.name)
        assert.is_false(nd:is_effectively_visible(), nd.name)
      end
    end
  end)

  it("所有面板节点均由 UiFactory 注入，client.arena_panels 仅可经 Spoke 公开门面导入", function()
    local filenames = {}
    for entry in lfs.dir("client/arena_panels") do
      if entry:match("%.lua$") then filenames[#filenames + 1] = entry end
    end
    table.sort(filenames)
    assert.is_true(#filenames > 0)
    for _, filename in ipairs(filenames) do
      local path = "client/arena_panels/" .. filename
      local _, svs = scan_source(path, read_text(path))
      if #svs > 0 then error(table.concat(svs, "\n")) end
    end
    local f = io.open("client/arena_panels/api.lua", "rb")
    assert.is_not_nil(f)
    f:close()
  end)

  it("复活界面文本映射取自受控字阶，左右对称与顶对齐", function()
    local expected_fonts = {
      ["1920x1080"] = { 40, 32, 28, 32, 24 }, ["720x1280"] = { 22, 18, 16, 18, 16 },
      ["1280x720"] = { 27, 21, 19, 21, 16 },
    }
    for _, vp in ipairs({ { 1920, 1080 }, { 720, 1280 }, { 1280, 720 } }) do
      local sw, sh = vp[1], vp[2]
      local factory, frame = FakeUiFactory.new(), UiKit.Layout.new_frame()
      assert.is_true(UiKit.Layout.compute_into(sw, sh, frame))
      local panel = UiKit.RevivePanel.new(factory):Init()
      assert.is_true(panel:Relayout(sw, sh))
      panel:Update(full_revive_snap())
      local n, tag = factory.nodes, sw .. "x" .. sh
      local exp = expected_fonts[tag]
      local cd = n.revive_countdown_card:world_rect()
      assert.are.equal(frame.modal_top, cd.y, tag)
      assert.are.equal(cd.x, sw - cd.x - cd.w, tag)
      assert.is_true(n.revive_countdown_caption.FontSize == exp[1] and n.revive_countdown_value.FontSize == exp[1]
        and n.revive_shop_title.FontSize == exp[1], tag)
      assert.is_true(n.revive_shop_SNAKE_BODY_name.FontSize == exp[2]
        and n.revive_shop_SNAKE_BODY_price.FontSize == exp[2] and n.revive_shop_SNAKE_BODY_level.FontSize == exp[2]
        and n.revive_mode_paradise_coin_label.FontSize == exp[2] and n.revive_mode_paradise_coin_price.FontSize == exp[2],
        tag)
      assert.is_true(n.revive_countdown_effect.FontSize == exp[3] and n.revive_shop_SNAKE_BODY_status.FontSize == exp[3]
        and n.revive_mode_keep_revive_effect.FontSize == exp[3] and n.revive_feedback_text.FontSize == exp[3], tag)
      assert.is_true(n.revive_shop_SNAKE_BODY_button._label.FontSize == exp[4]
        and n.revive_mode_keep_revive_button._label.FontSize == exp[4], tag)
      assert.is_true(n.revive_death_cause.FontSize == exp[1] and n.revive_mode_paradise_coin_status.FontSize == exp[5],
        tag)
      panel:dispose()
    end
  end)

  it("HTML 视觉预览真源与 ADR-0004 字阶描述和 Tokens.FONT_SIZE 保持一致", function()
    local html, tokens = read_text("client/arena_panels/ui-design-mock.html"), UiKit.Tokens.FONT_SIZE
    for _, name in ipairs({ "TITLE", "HEADING", "SUBTITLE", "BUTTON", "BODY", "CAPTION" }) do
      local var = "--font-" .. name:lower()
      assert.is_truthy(html:find(var .. ": " .. tokens[name] .. "px;", 1, true), var)
    end
    local adr = read_text("docs/adr/0004-ui-mixed-theme-and-dev-gm-boundary.md")
    assert.is_truthy(adr:find("标题 40、次级标题 36、副标题 32、按钮/正文 28、说明 24", 1, true), "ADR-0004 字阶")
    assert.is_nil(adr:find("标题 32、副标题 24、按钮/正文 20、说明 16", 1, true), "ADR-0004 旧字阶")
    for _, pair in ipairs({
      { "--revive-font-compact-title: ", "22px" }, { "--revive-font-compact-subtitle: ", "18px" },
      { "--revive-font-compact-body: ", "16px" }, { "--revive-font-compact-caption: ", "16px" },
    }) do
      assert.is_truthy(html:find(pair[1] .. pair[2] .. ";", 1, true), "HTML 窄屏语义字阶 " .. pair[2])
    end
    assert.is_nil(html:find(".shop-row, .revive-price { font-size: var(--font-caption); }", 1, true),
      "窄屏 HTML 不得将商品字阶降为 CAPTION")
    assert.is_truthy(html:find("font-size: var(--revive-font-subtitle);", 1, true), "HTML 商品字阶复用语义变量")
    for _, raw in ipairs({ "gap: 4px;", "padding: 204px 144px 24px;", "padding: 236px 20px 12px;" }) do
      assert.is_nil(html:find(raw, 1, true), "HTML 间距须收口到 :root 变量: " .. raw)
    end
    assert.is_truthy(html:find("gap: var(--shop-row-gap);", 1, true), "HTML 宽屏商城行间距引用根变量")
    assert.is_truthy(html:find("gap: var(--shop-row-gap-compact);", 1, true), "HTML 窄屏商城行间距引用根变量")
    assert.is_truthy(html:find("gap: var(--grid);", 1, true), "HTML 技能按钮间距引用 --grid")
    assert.is_truthy(html:find("padding: var(--revive-pad-top) var(--revive-pad-x) var(--revive-pad-bottom);", 1, true),
      "HTML 复活间距引用根变量")
    assert.is_truthy(adr:find("左右水平安全边距", 1, true), "ADR-0004 复活安全边距")
    assert.is_truthy(adr:find("取消剩余高度的二次垂直居中", 1, true), "ADR-0004 复活顶对齐")
  end)

  it("各面板与 bootstrap 复用布局工具，复活面板仅投影共享布局", function()
    local consumers = {
      { "client/arena_panels/color_panel.lua", "Layout.Util" },
      { "client/arena_panels/hud_panel.lua", "Layout.Util" },
      { "client/arena_panels/leaderboard_panel.lua", "Layout.Util" },
      { "client/arena_panels/revive_panel.lua", "Layout.compute_revive_into(" },
      { "client/gate/bootstrap.lua", "LayoutUtil" },
    }
    for _, consumer in ipairs(consumers) do
      local path, source = consumer[1], read_text(consumer[1])
      assert.is_truthy(source:find(consumer[2], 1, true), path)
      if path == "client/arena_panels/revive_panel.lua" then
        assert.is_nil(source:find("Layout.Util", 1, true), path)
        assert.is_nil(source:find("LayoutUtil", 1, true), path)
      end
      for _, fn in ipairs({ "valid_resolution", "round", "scaled_font" }) do
        assert.is_nil(source:find("local function " .. fn, 1, true), path)
      end
    end
  end)

  it("榜单最终几何由 ui_layout 产出，面板只投影消费矩形", function()
    local L = UiKit.Layout
    assert.is_function(L.new_leaderboard_grid)
    local frame, grid, rect = L.new_frame(), L.new_leaderboard_grid(), L.new_rect()
    assert.is_true(L.compute_into(1920, 1080, frame))
    L.leaderboard_grid(frame, grid, rect, false)
    assert.are.equal(grid.body_y + grid.podium_h + grid.gap, grid.list_rect.y)
    assert.are.equal(grid.self_y - grid.gap - grid.list_rect.y, grid.list_rect.h)
    assert.are.equal(grid.left, grid.list_rect.x)
    assert.are.equal(grid.inner, grid.list_rect.w)
    assert.are.equal(grid.left, grid.title_rect.x)
    assert.are.equal(grid.podium_w, grid.podium_rects[2].w)
    assert.are.equal(grid.podium_h, grid.podium_rects[1].h)
    L.leaderboard_grid(frame, grid, rect, true)
    assert.are.equal(grid.body_y, grid.list_rect.y)
    local src = read_text("client/arena_panels/leaderboard_panel.lua")
    for _, raw in ipairs({ "grid.self_y - grid.gap", "m.podium_h - offset", "math.floor(height / 3)", "m.left + column" }) do
      assert.is_nil(src:find(raw, 1, true), raw)
    end
    assert.is_truthy(src:find("place_rect(self, st.title, m.title_rect", 1, true))
    assert.is_truthy(src:find("place_rect(self, st.mine, m.self_rect", 1, true))
  end)
end)
