-- EggyUI HUD 面板：Init 经注入工厂创建并缓存节点句柄，运行期只原地更新文本与布局字段。
local Kernel = require("common.arena_rules.api")
local Spoke = require("common.packages.spoke.api")
local Tokens = require("client.arena_panels.ui_tokens")
local Layout = require("client.arena_panels.ui_layout")
local PanelBase = require("client.arena_panels.panel_base")
local Settings = require("client.arena_panels.hud_settings")

local TICK_RATE, skills = Kernel.Config.TICK_RATE, Tokens.SKILLS
local expect, place, set_visible_list = PanelBase.expect, PanelBase.place, PanelBase.set_visible_list

local EMPTY_TEXT, MUD_SLOWED_TEXT = "", "生效中"
local PULSE_DURATION_S = 0.22
local CAST_TIMEOUT_S, PICKUP_POP_S, CAST_WAVE_S = 1, 0.20, 0.36
local PRESS_END_REMAINING_S = CAST_TIMEOUT_S - 0.08
local PULSE_INDEX = { score = 1, segments = 2, speed = 3, size = 4, magnet = 5, skill = 6 }
local REQUIRED_METHODS = { "create_label", "create_image", "create_container", "create_clipping" }
local STAT_ROWS = {
  { id = "score", label = "积分" }, { id = "segments", label = "蛇身节" },
  { id = "speed", label = "速度", accent = true }, { id = "size", label = "体型", accent = true },
  { id = "magnet", label = "吸收", accent = true },
}
local STATUS_ROWS = {
  { id = "speed_boots", short = "加速", label = skills.SpeedBoots.label, icon = skills.SpeedBoots.icon, field = "speed_boots_ticks" },
  { id = "giantize", short = "巨大", label = skills.Giantize.label, icon = skills.Giantize.icon, field = "giantize_ticks" },
  { id = "vacuum", short = "吸附", label = skills.Vacuum.label, icon = skills.Vacuum.icon, field = "vacuum_ticks" },
  { id = "golden_bell", short = "金钟", label = skills.GoldenBell.label, icon = skills.GoldenBell.icon, field = "golden_bell_ticks" },
  { id = "mud_swamp", short = "泥沼", label = skills.MudSwamp.label, icon = skills.MudSwamp.icon, field = "mud_slowed_ticks", mud = true },
  { id = "protection", short = "保护", label = "出生保护", field = "protection_ticks" },
}
local EMPTY_BUFFS = {
  speed_boots_ticks = 0, giantize_ticks = 0, vacuum_ticks = 0,
  golden_bell_ticks = 0, protection_ticks = 0, mud_slowed = false, mud_slowed_ticks = 0,
}

---@class ClientHudPanel: ClientPanelRuntime
---@field _m table
---@field _revision SpokeState
---@field _visible SpokeState
---@field _stat_rows table[]
---@field _badges table[]
---@field _skill_cast_nodes { button: ClientPanelNode?, icon: ClientPanelNode?, caption: ClientPanelNode?, disc: ClientPanelNode?, badge: ClientPanelNode?, wave: ClientPanelNode?, clip: ClientPanelNode? }
---@field _skill_cast_list ClientPanelNode[]
---@field _skill_marks ClientPanelNode[]
---@field _cast { phase: string, remaining: number, entity_id: integer?, cast_seq: integer? }
local HudPanel = {}
HudPanel.__index = HudPanel
PanelBase.bind_runtime(HudPanel)

local project

local function write_status(entry, def, value, mud_active)
  if def.mud then
    if mud_active ~= true then
      entry.active, entry.remaining_ticks, entry.remaining_s = false, nil, nil
      entry.text = EMPTY_TEXT
      return
    end
    if (value or 0) <= 0 then
      entry.active, entry.remaining_ticks, entry.remaining_s = true, nil, nil
      entry.text = MUD_SLOWED_TEXT
      return
    end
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
    _stat_rows = {}, _stat_vis = {}, _badges = {}, _skill_cast_nodes = {}, _skill_cast_list = {},
    _skill_marks = {},
    _cast = { phase = "hidden", remaining = 0 },
  }, HudPanel)
end

local function set_cast(self, phase, duration)
  local cast = self._cast
  if cast.phase == phase and duration == nil then return end
  cast.phase, cast.remaining = phase, duration or 0
  PanelBase.bump(self._revision)
end

local function sync_cast(self, snake, skill)
  local cast = self._cast
  local entity = snake and snake.entity_id
  local same = entity ~= nil and entity == cast.entity_id
  if not same then cast.cast_seq = nil end
  cast.entity_id = entity
  if not snake or self._visible:now() == false then
    set_cast(self, "hidden")
  else
    local seq = snake.skill_cast_seq or 0
    local confirmed = cast.phase == "pending" and same and (seq > (cast.cast_seq or 0) or skill == nil)
    cast.cast_seq = seq
    if confirmed then
      set_cast(self, "success", CAST_WAVE_S)
    elseif skill ~= nil then
      if not same or skill ~= self._view.held_skill or cast.phase == "hidden" then
        set_cast(self, "pickup", PICKUP_POP_S)
      end
    elseif same and cast.phase == "pending" then
      set_cast(self, "success", CAST_WAVE_S)
    elseif not same or cast.phase ~= "success" then
      set_cast(self, "hidden")
    end
  end
end

local function flush_cast(self)
  PanelBase.sync(self, project)
  if self._factory._flush_panel ~= nil then self._factory:_flush_panel() end
end

local function cast_ready(self)
  local phase = self._cast.phase
  return not self._disposed and (phase == "pickup" or phase == "ready" or phase == "pressed"
    or (phase == "success" and self._view.held_skill ~= nil))
end

function HudPanel:cast_skill()
  if not cast_ready(self) then return false end
  local send = self._m.on_cast_skill
  set_cast(self, "pending", CAST_TIMEOUT_S)
  local sent = send ~= nil and send() == true
  if not sent and self._cast.phase == "pending" then set_cast(self, "ready") end
  flush_cast(self)
  return sent
end

function HudPanel:cancel_cast()
  if self._disposed or not self._initialized then return end
  set_cast(self, "hidden")
  PanelBase.sync(self, project)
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
  local cast = self._cast
  if cast.remaining > 0 then
    local previous = cast.remaining
    cast.remaining = cast.remaining - dt
    if cast.remaining <= 0 then
      set_cast(self, cast.phase == "success" and "hidden" or "ready")
      PanelBase.sync(self, project)
    elseif cast.phase ~= "pending"
      or (previous > PRESS_END_REMAINING_S and cast.remaining <= PRESS_END_REMAINING_S) then
      PanelBase.bump(self._revision)
      PanelBase.sync(self, project)
    end
  end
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

  local opts = PanelBase.card_opts(nil, C.HUD_SURFACE, Z.HUD_BG, Tokens.STRETCH.HUD_CARD, Tokens.OPACITY.HUD_SURFACE)
  local card_bg = PanelBase.create_image(self, "hud_card_bg", opts, "direct")
  local status_bg = PanelBase.create_container(self, "hud_status_bg", { z_order = Z.HUD_BG }, "direct")
  PanelBase.init_field(self, status_bg, "set_disabled", true)
  local sv = { card_bg }
  self._card_bg, self._status_bg, self._stat_vis = card_bg, status_bg, sv
  for i, key in ipairs(STAT_ROWS) do
    local p, vc = "stat_" .. key.id, key.accent and C.HUD_ACCENT or C.HUD_TEXT
    self._stat_rows[i] = {
      caption = cl(self, p .. "_caption", card_bg, C.HUD_LABEL, false, F.CAPTION, "left", ZC, key.label, "direct", sv),
      value = cl(self, p .. "_value", card_bg, vc, true, key.accent and F.CAPTION or F.HEADING,
        "right", ZC, EMPTY_TEXT, "direct_text", sv),
    }
  end
  local sk_btn = PanelBase.create_image(self, "skill_cast_button", {
    image = Tokens.ASSET.CIRCLE, color = C.HUD_SKILL_CLEAR, touch_enabled = true,
    swallow_touch = true, z_order = Z.HUD_ACCENT,
  }, "direct")
  if sk_btn.set_disabled ~= nil then sk_btn:set_disabled(true) end
  local disc = PanelBase.create_image(self, "skill_cast_disc", {
    parent = sk_btn, image = Tokens.ASSET.CIRCLE, color = C.HUD_SKILL_RING, z_order = ZC,
  }, "direct")
  local sk_clip = PanelBase.create_clipping(self, "skill_cast_icon_clip", {
    parent = sk_btn, image = Tokens.ASSET.CIRCLE, alpha_threshold = 0.05, inverted = false, enabled = true,
    z_order = Z.HUD_ACCENT,
  }, "direct")
  local sk_icon = PanelBase.create_image(self, "skill_cast_icon", {
    parent = sk_clip, image = EMPTY_TEXT, color = C.TINT_WHITE, z_order = Z.HUD_ACCENT,
  }, "direct")
  if sk_icon.set_image ~= nil then sk_icon:set_image(EMPTY_TEXT) end
  self._skill_marks = {}
  for index = 1, Tokens.SKILL_MARK_COUNT do
    self._skill_marks[index] = PanelBase.create_image(self, "skill_cast_icon_mark_" .. index, {
      parent = sk_btn, image = Tokens.ASSET.BLOCK, z_order = Z.HUD_ACCENT + index,
    }, "direct")
  end
  local skill_badge = PanelBase.create_image(self, "skill_cast_badge",
    PanelBase.card_opts(nil, C.HUD_SURFACE, ZC, Tokens.STRETCH.HUD_CARD, Tokens.OPACITY.HUD_SURFACE), "direct")
  local sk_cap = cl(self, "skill_cast_caption", skill_badge, C.HUD_TEXT, true, F.SUBTITLE, "center", Z.HUD_ACCENT,
    EMPTY_TEXT, "direct_text")
  local wave = PanelBase.create_image(self, "skill_cast_wave", {
    image = Tokens.ASSET.CIRCLE, color = C.HUD_ACCENT, opacity = Tokens.OPACITY.HUD_SKILL_WAVE, z_order = ZC,
  }, "direct")
  self._skill_cast_nodes = {
    button = sk_btn, icon = sk_icon, caption = sk_cap, disc = disc,
    badge = skill_badge, wave = wave, clip = sk_clip,
  }
  self._skill_cast_list = { sk_btn, sk_icon, sk_cap, disc, skill_badge, wave, sk_clip }
  if sk_btn.on_click == nil or not sk_btn:on_click(function() self:cast_skill() end) then
    error("UI 工厂绑定技能释放按钮失败: skill_cast_button", 2)
  end
  if sk_btn.on_touch_began == nil or not sk_btn:on_touch_began(function()
    if cast_ready(self) then
      set_cast(self, "pressed")
      flush_cast(self)
    end
  end) then error("UI 工厂绑定技能按钮按下态失败: skill_cast_button", 2) end
  if sk_btn.on_touch_ended == nil or not sk_btn:on_touch_ended(function()
    if not self._disposed and self._cast.phase == "pressed" then
      set_cast(self, "ready")
      flush_cast(self)
    end
  end) then
    error("UI 工厂绑定技能按钮抬起态失败: skill_cast_button", 2)
  end

  for index, key in ipairs(STATUS_ROWS) do
    local prefix = "status_" .. key.id
    local style = PanelBase.card_opts(status_bg, C.HUD_SURFACE, Z.HUD_BG, Tokens.STRETCH.SUB_CARD, Tokens.OPACITY.HUD_SURFACE)
    local badge = PanelBase.create_image(self, prefix .. "_badge", style, "direct")
    local icon = key.icon and PanelBase.create_image(self, prefix .. "_icon", {
      parent = badge, image = key.icon, color = C.TINT_WHITE, z_order = ZC,
    }, "direct")
    self._badges[index] = {
      definition = key,
      background = badge, icon = icon,
      name = cl(self, prefix .. "_name", badge, C.HUD_TEXT, false, F.CAPTION, "center", ZC, key.label, "direct"),
      time = cl(self, prefix .. "_time", badge, C.HUD_ACCENT, true, F.CAPTION, "center", ZC, EMPTY_TEXT, "direct_text"),
    }
  end
  if self._factory.change_preferences then self._settings = Settings.Init(self) end
  self._initialized = true
  return self
end

local function layout_nodes(self, _, sh)
  local f = self._frame
  if self._settings then Settings.Relayout(self, self._settings, f) end
  local cap_f = Layout.Util.scaled_font(Tokens.FONT_SIZE.CAPTION, f.scale, Layout.MIN_FONT_SIZE)
  PanelBase.place_rect(self, self._card_bg, f.hud_card, nil, sh)
  for index, row in ipairs(self._stat_rows) do
    local left, top, label_w, value_x, value_w, height, caption, value, value_top = Layout.hud_stat(f, index)
    place(self, row.caption, left, top, label_w, height, caption)
    place(self, row.value, value_x, value_top or top, value_w, height, value)
  end
  PanelBase.place_rect(self, self._status_bg, f.hud_status, nil, sh)
  for index, badge in ipairs(self._badges) do
    place(self, badge.background, Layout.hud_badge(f, index))
    if badge.icon and not f.tight_hud then PanelBase.place_rect(self, badge.icon, f.badge_icon) end
    expect(self, badge.name, "set_text", f.narrow_hud and badge.definition.short or badge.definition.label)
    PanelBase.place_rect(self, badge.name, badge.icon and f.badge_name or f.badge_protection_name, cap_f)
    PanelBase.place_rect(self, badge.time, f.badge_time, cap_f)
  end
  local sn = self._skill_cast_nodes
  PanelBase.place_rect(self, sn.button, f.skill_button, nil, sh)
  PanelBase.place_rect(self, sn.badge, f.skill_button_caption, nil, sh)
  place(self, sn.caption, 0, 0, f.skill_button_caption.w, f.skill_button_caption.h, f.skill_caption_font)
end

local function project_cast(self, visible)
  local view, frame, cast = self._view, self._frame, self._cast
  local sn = self._skill_cast_nodes
  local button, image, caption, disc, badge, wave, clip =
    sn.button, sn.icon, sn.caption, sn.disc, sn.badge, sn.wave, sn.clip
  local phase, remaining = cast.phase, cast.remaining
  local shown = visible and phase ~= "hidden" and view.held_skill ~= nil
  local success = visible and phase == "success"
  expect(self, button, "set_visible", shown)
  expect(self, image, "set_visible", shown)
  expect(self, clip, "set_visible", shown)
  expect(self, disc, "set_visible", shown)
  local caption_visible = (shown or success) and frame.preferences.skill_caption_mode == "caption"
  expect(self, badge, "set_visible", caption_visible)
  expect(self, caption, "set_visible", caption_visible)
  expect(self, wave, "set_visible", success)
  if success then
    local left, top, width, height = Layout.skill_wave(frame, remaining / CAST_WAVE_S)
    place(self, wave, left, top, width, height, nil, frame.height)
  end
  local down = phase == "pressed" or (phase == "pending" and remaining > PRESS_END_REMAINING_S)
  local pop = phase == "pickup" and remaining / PICKUP_POP_S or 0
  local icon = frame.skill_button_icon
  local left, top, size, icon_top = Layout.skill_face(frame, pop, down)
  place(self, disc, left, top, size, size)
  place(self, clip, icon.x, icon_top, icon.w, icon.h)
  place(self, image, 0, 0, icon.w, icon.h)
  local ring = phase == "pending" and Tokens.COLOR.HUD_ACCENT
    or phase == "pickup" and Tokens.COLOR.HUD_SKILL_RING_PRESS or Tokens.COLOR.HUD_SKILL_CLEAR
  expect(self, button, "set_rgba", ring)
  expect(self, disc, "set_rgba", down and Tokens.COLOR.HUD_SKILL_RING_PRESS or Tokens.COLOR.HUD_SKILL_RING)
  expect(self, button, "set_disabled", not shown or not cast_ready(self))
  expect(self, image, "set_image", view.held_skill_icon or EMPTY_TEXT)
  expect(self, caption, "set_text", success and "已施放" or view.held_skill_name or EMPTY_TEXT)
  local spec = skills[view.held_skill]
  local marks = shown and spec and spec.marks or nil
  for index, node in ipairs(self._skill_marks) do
    local layer = marks and marks[index]
    expect(self, node, "set_visible", layer ~= nil)
    if layer then
      expect(self, node, "set_image", layer[1])
      expect(self, node, "set_rgba", layer[2])
      local mx, my, mw, mh = Layout.skill_mark_rect(layer, icon.w)
      place(self, node, icon.x + mx, icon_top + my, mw, mh)
    end
  end
end

project = function(self, width, height, visible, mask)
  if width == nil then
    width, height, visible, mask = self._width:now(), self._height:now(), self._visible:now() == true, self._m.mask
  end
  local reflow = PanelBase.apply_layout(self, width, height, layout_nodes) or self._badge_mask ~= mask
  local view, stat_rows, sn = self._view, self._stat_rows, self._skill_cast_nodes
  if self._settings then Settings.Update(self, self._settings, visible) end
  project_cast(self, visible)
  visible = visible and not (self._settings and self._settings.open)
  set_visible_list(self, self._stat_vis, visible)

  local active = 0
  expect(self, self._status_bg, "set_visible", visible and mask ~= 0)
  for index, badge in ipairs(self._badges) do
    local entry = self._m.status[index]
    local shown = visible and entry.active
    if reflow and entry.active and self._layout_width then
      active = active + 1
      place(self, badge.background, Layout.hud_badge(self._frame, active))
    end
    expect(self, badge.background, "set_visible", shown)
    expect(self, badge.name, "set_visible", shown)
    expect(self, badge.time, "set_visible", shown)
    if badge.icon then expect(self, badge.icon, "set_visible", shown and not self._frame.tight_hud) end
    local text = entry.text
    if shown and self._frame.narrow_hud then
      local seconds = entry.remaining_s and math.ceil(entry.remaining_s)
      text = seconds and (seconds < 10 and PanelBase.pair_text("short_seconds", seconds, "秒", "")
        or PanelBase.number_text(seconds)) or "生效"
    end
    expect(self, badge.time, "set_text", entry.active and text or EMPTY_TEXT)
  end
  self._badge_mask = mask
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
      expect(self, sn.caption, "set_text_color", sk_on and C.HUD_ACCENT or C.HUD_TEXT)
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
  local player = source and source.local_player
  local active = snake and not snake.leaving and not (player and player.revive)
  local skill = active and snake.held_skill or nil
  sync_cast(self, active and snake or nil, skill)
  local changed = PanelBase.sync_snake_stats(b, m.attr, snake) or b.held_skill ~= skill
  b.held_skill = skill
  b.held_skill_name = skill ~= nil and PanelBase.skill_name(skill) or nil
  b.held_skill_icon = skills[skill] and skills[skill].icon or nil

  local mask = 0
  for i = 1, #STATUS_ROWS do
    local def, entry = STATUS_ROWS[i], m.status[i]
    local prev_active, prev_text = entry.active, entry.text
    write_status(entry, def, sb[def.field], sb.mud_slowed)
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
function HudPanel:set_visible(visible)
  if not self._disposed and self._visible:now() ~= visible then
    if visible and self._view.held_skill ~= nil then
      set_cast(self, "pickup", PICKUP_POP_S)
    else
      set_cast(self, "hidden")
    end
  end
  return PanelBase.set_visible(self, "HudPanel", visible, project)
end

-- 释放时先隐藏整按钮并关闭触控，再沿用基座停投与释放自持树，保证旧句柄不可见且不可触发。
function HudPanel:dispose()
  if self._disposed then return end
  local sn = self._skill_cast_nodes
  set_cast(self, "hidden")
  if sn.button ~= nil and sn.button.set_disabled ~= nil then pcall(sn.button.set_disabled, sn.button, true) end
  for i = 1, #self._skill_cast_list do
    local node = self._skill_cast_list[i]
    if node ~= nil and node.set_visible ~= nil then pcall(node.set_visible, node, false) end
  end
  for i = 1, #self._skill_marks do
    local node = self._skill_marks[i]
    if node ~= nil and node.set_visible ~= nil then pcall(node.set_visible, node, false) end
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
