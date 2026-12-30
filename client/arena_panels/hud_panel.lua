-- EggyUI HUD 面板：Init 经注入工厂创建并缓存节点句柄，运行期只原地更新文本与布局字段。
--
-- 信息密度：左侧冷暗主卡展开 5 行（积分、蛇身节、速度、体型、吸收）+ 下方 6 行状态卡（无激活时整卡隐藏）；
-- 右下自绘圆形技能施放按钮仅在 HUD 且权威快照持有技能时显示，原地切换 10 技能图标与名称。
local Kernel = require("common.arena_rules.api")
local Spoke = require("common.packages.spoke.api")
local Tokens = require("client.arena_panels.ui_tokens")
local Layout = require("client.arena_panels.ui_layout")
local PanelBase = require("client.arena_panels.panel_base")

local TICK_RATE, skills = Kernel.Config.TICK_RATE, Tokens.SKILLS
local expect, place, s4, font, max1 = PanelBase.expect, PanelBase.place, PanelBase.s4, PanelBase.font, PanelBase.max1
local round4, set_visible_list = Layout.Util.round4, PanelBase.set_visible_list

local EMPTY_TEXT, MUD_SLOWED_TEXT = "", "生效中"
local PULSE_DURATION_S = 0.22
local PULSE_INDEX = { score = 1, segments = 2, speed = 3, size = 4, magnet = 5, skill = 6 }
local REQUIRED_METHODS = { "create_label", "create_image" }
local STAT_ROWS = {
  { id = "score", label = "积分" }, { id = "segments", label = "蛇身节" },
  { id = "speed", label = "速度", accent = true }, { id = "size", label = "体型", accent = true },
  { id = "magnet", label = "吸收", accent = true },
}
local STATUS_ROWS = {
  { id = "speed_boots", label = skills.SpeedBoots.label, icon = skills.SpeedBoots.icon, field = "speed_boots_ticks" },
  { id = "giantize", label = skills.Giantize.label, icon = skills.Giantize.icon, field = "giantize_ticks" },
  { id = "vacuum", label = skills.Vacuum.label, icon = skills.Vacuum.icon, field = "vacuum_ticks" },
  { id = "golden_bell", label = skills.GoldenBell.label, icon = skills.GoldenBell.icon, field = "golden_bell_ticks" },
  { id = "mud_swamp", label = skills.MudSwamp.label, icon = skills.MudSwamp.icon, field = "mud_slowed", mud = true },
  { id = "protection", label = "出生保护", field = "protection_ticks" },
}
local EMPTY_BUFFS = {
  speed_boots_ticks = 0, giantize_ticks = 0, vacuum_ticks = 0,
  golden_bell_ticks = 0, protection_ticks = 0, mud_slowed = false,
}

---@class ClientHudPanel: ClientPanelRuntime
---@field _m table
---@field _revision SpokeState
---@field _visible SpokeState
---@field _sl table
---@field _stat_rows table[]
---@field _status_rows table[]
---@field _skill_cast_nodes ClientPanelNode[]
local HudPanel = {}
HudPanel.__index = HudPanel
PanelBase.bind_runtime(HudPanel)

local project

local function write_status(entry, def, value)
  if def.mud then
    local slowed = value == true
    entry.active, entry.remaining_ticks, entry.remaining_s = slowed, nil, nil
    entry.text = slowed and MUD_SLOWED_TEXT or EMPTY_TEXT
    return
  end
  local rem = (value or 0) > 0 and value or 0
  entry.active, entry.remaining_ticks, entry.remaining_s = rem > 0, rem, rem / TICK_RATE
  entry.text = PanelBase.ticks_text(rem, TICK_RATE)
end

---@param factory ClientPanelFactory
---@param options table?
---@return ClientHudPanel
function HudPanel.new(factory, options)
  local on_cast = type(options) == "table" and options.on_cast_skill or nil
  if on_cast ~= nil and type(on_cast) ~= "function" then
    error("HudPanel.new 的 options.on_cast_skill 必须是函数", 3)
  end
  local backing, attr = PanelBase.new_snake_stats()
  local st = { {}, {}, {}, {}, {}, {} }
  for i, def in ipairs(STATUS_ROWS) do write_status(st[i], def, 0) end
  backing.buffs = PanelBase.readonly({
    speed_boots = PanelBase.readonly(st[1]), giantize = PanelBase.readonly(st[2]),
    vacuum = PanelBase.readonly(st[3]), golden_bell = PanelBase.readonly(st[4]),
  })
  backing.debuffs = PanelBase.readonly({ mud_swamp = PanelBase.readonly(st[5]) })
  backing.protection = PanelBase.readonly(st[6])
  return PanelBase.base(factory, "HudPanel", REQUIRED_METHODS, {
    _m = { backing = backing, attr = attr, status = st, mask = 0, pulse_rem = { 0, 0, 0, 0, 0, 0 }, pulse_mask = 0,
      on_cast_skill = on_cast },
    _view = PanelBase.readonly(backing), _revision = Spoke.State.new(0), _visible = Spoke.State.new(),
    _sl = { ready = false }, _stat_rows = {}, _stat_vis = {}, _status_rows = {}, _skill_cast_nodes = {},
    _skill_cast_pressed = false,
  }, HudPanel)
end

-- 触发指定统计行或技能卡的短时高亮脉冲（零热路径表/字符串分配，仅状态翻转时写颜色）。
---@param target string
function HudPanel:pulse_stat(target)
  if self._disposed or not self._initialized then return end
  local idx = PULSE_INDEX[target]
  if idx == nil then return end
  local m = self._m
  m.pulse_rem[idx] = PULSE_DURATION_S
  local bit = 1 << (idx - 1)
  if (m.pulse_mask & bit) == 0 then
    m.pulse_mask = m.pulse_mask | bit
    PanelBase.bump(self._revision)
    PanelBase.sync(self, nil)
  end
end

---@param dt number
function HudPanel:advance_pulse(dt)
  if self._disposed or not self._initialized or type(dt) ~= "number" or dt <= 0 then return end
  local m = self._m
  if m.pulse_mask == 0 then return end
  local rem, changed = m.pulse_rem, false
  for i = 1, 6 do
    local t = rem[i]
    if t > 0 then
      t = t - dt
      if t <= 0 then
        rem[i] = 0
        m.pulse_mask = m.pulse_mask & ~(1 << (i - 1))
        changed = true
      else
        rem[i] = t
      end
    end
  end
  if changed then
    PanelBase.bump(self._revision)
    PanelBase.sync(self, nil)
  end
end

---@return ClientHudPanel
function HudPanel:Init()
  if not PanelBase.begin_init(self) then return self end
  local C, F, Z, cl = Tokens.COLOR, Tokens.FONT_SIZE, Tokens.Z, PanelBase.create_label
  local ZC = Z.HUD_CONTENT

  local function bg(name)
    local opts = PanelBase.card_opts(nil, C.HUD_SURFACE, Z.HUD_BG, Tokens.STRETCH.HUD_CARD, Tokens.OPACITY.HUD_SURFACE)
    return PanelBase.create_image(self, name, opts, "direct")
  end
  local card_bg, status_bg = bg("hud_card_bg"), bg("hud_status_bg")
  local sv = { card_bg }
  self._card_bg, self._status_bg, self._stat_vis = card_bg, status_bg, sv
  for i, key in ipairs(STAT_ROWS) do
    local p, vc = "stat_" .. key.id, key.accent and C.HUD_ACCENT or C.HUD_TEXT
    self._stat_rows[i] = {
      caption = cl(self, p .. "_caption", card_bg, C.HUD_LABEL, false, F.CAPTION, "left", ZC, key.label, "direct", sv),
      value = cl(self, p .. "_value", card_bg, vc, true, F.BODY, "right", ZC, EMPTY_TEXT, "direct_text", sv),
    }
  end
  local sk_btn = PanelBase.create_image(self, "skill_cast_button", {
    image = Tokens.ASSET.CIRCLE, color = C.HUD_SKILL_RING, touch_enabled = true,
    swallow_touch = true, z_order = Z.HUD_ACCENT,
  }, "direct")
  if sk_btn.set_disabled ~= nil then sk_btn:set_disabled(true) end
  local sk_icon = PanelBase.create_image(self, "skill_cast_icon", {
    parent = sk_btn, image = EMPTY_TEXT, color = C.TINT_WHITE, z_order = Z.HUD_ACCENT,
  }, "direct")
  if sk_icon.set_image ~= nil then sk_icon:set_image(EMPTY_TEXT) end
  self._skill_marks = {}
  for index = 1, Tokens.SKILL_MARK_COUNT do
    self._skill_marks[index] = PanelBase.create_image(self, "skill_cast_icon_mark_" .. index, {
      parent = sk_icon, image = Tokens.ASSET.BLOCK, z_order = Z.HUD_ACCENT + index,
    }, "direct")
  end
  local sk_cap = cl(self, "skill_cast_caption", sk_btn, C.HUD_TEXT, true, F.CAPTION, "center", Z.HUD_ACCENT,
    EMPTY_TEXT, "direct_text")
  self._skill_cast_nodes = { sk_btn, sk_icon, sk_cap }
  local function cast_ready()
    return not self._disposed and self._visible:now() == true and self._view.held_skill ~= nil
  end
  local function set_pressed(pressed)
    if self._disposed or self._skill_cast_pressed == pressed then return end
    self._skill_cast_pressed = pressed
    if sk_btn.set_rgba ~= nil then
      local color = pressed and C.HUD_SKILL_RING_PRESS or C.HUD_SKILL_RING
      expect(self, sk_btn, "set_rgba", color)
      sk_btn:set_rgba(color)
    end
    PanelBase.bump(self._revision)
    PanelBase.sync(self, project)
  end
  if sk_btn.on_click == nil or not sk_btn:on_click(function()
    if not cast_ready() then return end
    local cb = self._m.on_cast_skill
    if cb ~= nil then cb() end
  end) then error("UI 工厂绑定技能释放按钮失败: skill_cast_button", 2) end
  if sk_btn.on_touch_began == nil or not sk_btn:on_touch_began(function()
    if cast_ready() then set_pressed(true) end
  end) then error("UI 工厂绑定技能按钮按下态失败: skill_cast_button", 2) end
  if sk_btn.on_touch_ended == nil or not sk_btn:on_touch_ended(function() set_pressed(false) end) then
    error("UI 工厂绑定技能按钮抬起态失败: skill_cast_button", 2)
  end

  for i, key in ipairs(STATUS_ROWS) do
    local p, img = "status_" .. key.id, key.icon or EMPTY_TEXT
    local icon = PanelBase.create_image(self, p .. "_icon", { parent = status_bg, image = img, z_order = ZC }, "direct")
    if icon.set_image ~= nil then icon:set_image(img) end
    self._status_rows[i] = {
      icon = icon, icon_image = img,
      name = cl(self, p .. "_name", status_bg, C.HUD_LABEL, false, F.CAPTION, "left", ZC, key.label, "direct"),
      time = cl(self, p .. "_time", status_bg, C.HUD_TEXT, true, F.CAPTION, "right", ZC, EMPTY_TEXT, "direct_text"),
    }
  end
  self._initialized = true
  return self
end

local function layout_nodes(self, sw, sh)
  Layout.compute_into(sw, sh, self._frame)
  local f = self._frame
  local scale, pad, row_h, row_gap = f.scale, f.hud_pad, f.hud_row_height, f.hud_row_gap
  local vgap, cap_f, val_f = s4(8, scale, 4), font(Tokens.FONT_SIZE.CAPTION, scale), font(Tokens.FONT_SIZE.BODY, scale)

  local card = f.hud_card
  place(self, self._card_bg, card.x, card.y, card.w, card.h, nil, sh)
  local inner_w, cap_w = card.w - pad * 2, s4(104, scale, 64)
  if cap_w > inner_w - vgap - 32 then cap_w = math.max(32, math.floor(inner_w * 0.48)) end
  local val_w = math.tointeger(max1(inner_w - cap_w - vgap))
  for i = 1, #self._stat_rows do
    local row, ry = self._stat_rows[i], pad + (i - 1) * (row_h + row_gap)
    place(self, row.caption, pad, ry, cap_w, row_h, cap_f)
    place(self, row.value, pad + cap_w + vgap, ry, val_w, row_h, val_f)
  end

  local st, sl = f.hud_status, self._sl
  place(self, self._status_bg, st.x, st.y, st.w, st.h, nil, sh)
  local s_pad, s_h, s_gap = f.status_pad, f.status_row_height, f.status_row_gap
  local s_in_w, icon_sz = st.w - s_pad * 2, math.max(16, math.min(s_h, round4(32 * scale)))
  local name_w = math.min(s4(120, scale, 68), math.max(48, math.floor((s_in_w - icon_sz - vgap * 2) * 0.58)))
  local time_w = math.tointeger(max1(s_in_w - icon_sz - name_w - vgap * 2))
  local icon_off, name_x = math.floor((s_h - icon_sz) * 0.5), s_pad + icon_sz + vgap
  local time_x = name_x + name_w + vgap
  for i = 1, #self._status_rows do
    local row, ry = self._status_rows[i], s_pad + (i - 1) * (s_h + s_gap)
    place(self, row.icon, s_pad, ry + icon_off, icon_sz, icon_sz)
    place(self, row.name, name_x, ry, name_w, s_h, cap_f)
    place(self, row.time, time_x, ry, time_w, s_h, cap_f)
  end
  sl.x, sl.y, sl.w, sl.full_h, sl.pad, sl.row_h, sl.gap = st.x, st.y, st.w, st.h, s_pad, s_h, s_gap
  sl.icon_off, sl.name_x, sl.time_x, sl.ready = icon_off, name_x, time_x, true

  local sb, icon_r, cap_r, sn = f.skill_button, f.skill_button_icon, f.skill_button_caption, self._skill_cast_nodes
  place(self, sn[1], sb.x, sb.y, sb.w, sb.h, nil, sh)
  place(self, sn[2], icon_r.x, icon_r.y, icon_r.w, icon_r.h)
  place(self, sn[3], cap_r.x, cap_r.y, cap_r.w, cap_r.h, cap_f)
end

project = function(self, width, height, visible, mask)
  if width == nil then
    width, height, visible, mask = self._width:now(), self._height:now(), self._visible:now() == true, self._m.mask
  end
  local layout_changed = self._layout_width ~= width or self._layout_height ~= height
  PanelBase.apply_layout(self, width, height, layout_nodes)
  local sl = self._sl
  if sl.ready and (layout_changed or sl.mask ~= mask) then
    local active = 0
    for i = 1, #self._status_rows do
      local row = self._status_rows[i]
      if mask & (1 << (i - 1)) ~= 0 then
        active = active + 1
        local ry = sl.pad + (active - 1) * (sl.row_h + sl.gap)
        place(self, row.icon, sl.pad, ry + sl.icon_off)
        place(self, row.name, sl.name_x, ry)
        place(self, row.time, sl.time_x, ry)
      end
    end
    local box_h = active > 0 and (sl.pad * 2 + active * sl.row_h + (active - 1) * sl.gap) or sl.full_h
    place(self, self._status_bg, sl.x, sl.y, sl.w, box_h, nil, self._layout_height)
    sl.mask = mask
  end
  local view, stat_rows, sn = self._view, self._stat_rows, self._skill_cast_nodes
  local spec, skill_shown = skills[view.held_skill], visible and view.held_skill ~= nil
  set_visible_list(self, self._stat_vis, visible)
  set_visible_list(self, sn, skill_shown)
  if not skill_shown and self._skill_cast_pressed then self._skill_cast_pressed = false end
  if sn[1].set_rgba ~= nil then
    expect(self, sn[1], "set_rgba",
      (skill_shown and self._skill_cast_pressed) and Tokens.COLOR.HUD_SKILL_RING_PRESS or Tokens.COLOR.HUD_SKILL_RING)
  end
  if sn[1].set_disabled ~= nil then expect(self, sn[1], "set_disabled", not skill_shown) end
  expect(self, sn[2], "set_image", view.held_skill_icon or EMPTY_TEXT)
  expect(self, sn[3], "set_text", view.held_skill_name or EMPTY_TEXT)
  local marks = skill_shown and spec and spec.marks or nil
  for index, node in ipairs(self._skill_marks) do
    local layer = marks and marks[index]
    expect(self, node, "set_visible", layer ~= nil)
    if layer then
      expect(self, node, "set_image", layer[1])
      expect(self, node, "set_rgba", layer[2])
      place(self, node, Layout.skill_mark_rect(layer, self._frame.skill_button_icon.w))
    end
  end

  local shown_mask = visible and mask or 0
  expect(self, self._status_bg, "set_visible", visible and shown_mask ~= 0)
  for i = 1, #self._status_rows do
    local row, entry = self._status_rows[i], self._m.status[i]
    local row_shown = visible and (shown_mask & (1 << (i - 1)) ~= 0)
    expect(self, row.name, "set_visible", row_shown)
    expect(self, row.time, "set_visible", row_shown)
    expect(self, row.icon, "set_visible", row_shown and row.icon_image ~= EMPTY_TEXT)
    expect(self, row.time, "set_text", entry.active and entry.text or EMPTY_TEXT)
  end
  PanelBase.project_snake_stats(self, view, stat_rows[1].value, stat_rows[2].value,
    stat_rows[3].value, stat_rows[4].value, stat_rows[5].value)
  local pmask, C = self._m.pulse_mask, Tokens.COLOR
  if pmask ~= 0 or self._last_pulse_mask ~= 0 then
    local prev = self._last_pulse_mask or 0
    for i = 1, #STAT_ROWS do
      local bit = 1 << (i - 1)
      local on = (pmask & bit) ~= 0
      if on ~= ((prev & bit) ~= 0) then
        local base_col = STAT_ROWS[i].accent and C.HUD_ACCENT or C.HUD_TEXT
        expect(self, stat_rows[i].value, "set_text_color", on and C.GM_POS or base_col)
      end
    end
    local sk_bit = 1 << 5
    local sk_on = (pmask & sk_bit) ~= 0
    if sk_on ~= ((prev & sk_bit) ~= 0) then
      expect(self, sn[3], "set_text_color", sk_on and C.HUD_ACCENT or C.HUD_TEXT)
    end
    self._last_pulse_mask = pmask
  end
end

---@param source table?
---@return table
function HudPanel:Update(source)
  if self._disposed then return self._view end
  PanelBase.assert_init(self, "HudPanel")
  local snake, m = PanelBase.find_local_snake(source), self._m
  local b, sb = m.backing, snake and snake.buffs or EMPTY_BUFFS
  local skill = snake and snake.held_skill or nil
  local changed = PanelBase.sync_snake_stats(b, m.attr, snake) or b.held_skill ~= skill
  b.held_skill = skill
  b.held_skill_name = skill ~= nil and PanelBase.skill_name(skill) or nil
  b.held_skill_icon = skills[skill] and skills[skill].icon or nil

  local mask = 0
  for i = 1, #STATUS_ROWS do
    local def, entry = STATUS_ROWS[i], m.status[i]
    local prev_active, prev_text = entry.active, entry.text
    if def.mud then
      write_status(entry, def, sb[def.field] == true)
    else
      write_status(entry, def, sb[def.field] or 0)
    end
    if entry.active ~= prev_active or entry.text ~= prev_text then changed = true end
    if entry.active then mask = mask | (1 << (i - 1)) end
  end
  m.mask = mask
  if changed then PanelBase.bump(self._revision) end
  if self._visible:now() == nil then self._visible:set(true) end
  PanelBase.sync(self, project)
  return self._view
end

---@param visible boolean
---@return boolean
function HudPanel:set_visible(visible) return PanelBase.set_visible(self, "HudPanel", visible, project) end

-- 释放时先隐藏整按钮并关闭触控，再沿用基座停投与释放自持树，保证旧句柄不可见且不可触发。
function HudPanel:dispose()
  if self._disposed then return end
  local sn = self._skill_cast_nodes
  self._skill_cast_pressed = false
  if sn[1] ~= nil and sn[1].set_disabled ~= nil then pcall(sn[1].set_disabled, sn[1], true) end
  for i = 1, #sn do
    if sn[i].set_visible ~= nil then pcall(sn[i].set_visible, sn[i], false) end
  end
  PanelBase.dispose(self)
end

---@param sw number
---@param sh number
---@return boolean
function HudPanel:Relayout(sw, sh) return PanelBase.relayout(self, sw, sh, project, "HudPanel", true) end

---@param builder ClientPanelScope
function HudPanel:attach_spoke(builder)
  PanelBase.assert_init(self, "HudPanel", "HUD 面板")
  local mask = builder:call(Spoke.Memo.new(function(memo)
    memo:d(self._revision)
    return self._m.mask
  end))
  PanelBase.effect(self, builder, function(panel, effect)
    effect:d(panel._revision)
    project(panel, effect:d(panel._width), effect:d(panel._height), effect:d(panel._visible) == true, effect:d(mask))
  end)
end

return HudPanel
