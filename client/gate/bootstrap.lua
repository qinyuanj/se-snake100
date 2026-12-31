local Protocol = require("common.arena_messages.api").Protocol
local Kernel = require("common.arena_rules.api")
local UiKit = require("client.arena_panels.api")
local Channel = require("client.gate.channel")
local Input = require("client.gate.input")
local FeedbackRuntime = require("client.gate.feedback_runtime")
local ArenaViewApi = require("client.arena_view.api")
local Spoke = require("common.packages.spoke.api")

local Bootstrap, T, CH = {}, UiKit.Tokens, Protocol.CHANNELS
local last_color_by_account = {}
---@type ClientBootstrapSession?
local active_session = nil
---@type fun(s: ClientBootstrapSession)
local flush_control

local M_COLOR, M_REVIVE, M_HUD, M_LB, M_GM = "SelectColor", "ReviveWaiting", "HUD", "Leaderboard", "DevGM"
-- 占位世界换算：待实机探针校准，不视为已证实的米与引擎单位换算事实。
local M2U, RES_POLL_FRAMES, ENTER_RETRY_S, MOUNT_RETRY_S = 1, 30, 0.6, 1
local INPUT_BUFFER_WINDOW_S, RENDER_POOL_CAPACITY = 0.40, 416
local PREWARM_BUDGET_S, PREWARM_MAX_PER_FRAME, PREWARM_MAX_FRAME_DT_S = 0.0025, 6, 0.025
local function compute_scene_skill_pool_limit()
  local pool = Kernel.Config.NATURAL_SPAWN_POOL
  local skill_weight = 0
  for skill_id in pairs(Kernel.Config.SKILLS) do
    skill_weight = skill_weight + (pool.WEIGHTS[skill_id] or 0)
  end
  return math.ceil(pool.MAX_COUNT * skill_weight / pool.TOTAL_WEIGHT * 1.2)
end
-- 由自然刷新池上限与技能权重比例推导期望峰值，并保留 20% 阵亡爆出余量。
local SCENE_SKILL_POOL_LIMIT = compute_scene_skill_pool_limit()
-- 实机高频及技能拾取物 RenderUnit 错峰预热目标（总计 396 <= RENDER_POOL_CAPACITY 416，覆盖自然刷新翻倍后的高频食物及爆豆、技能入镜，避免触发 CreateUnit 尖峰）。
---@type string[]
local PREWARM_MESHES = {
  "official://mesh/59274", "official://mesh/58068", "official://mesh/59269", "official://mesh/54402",
  "official://mesh/55702", "official://mesh/58178", "official://mesh/58149", "official://mesh/90003",
  "official://mesh/400808", "official://mesh/57287", "official://mesh/58038", "official://mesh/50299",
  "official://mesh/7000250", "official://mesh/400807", "official://mesh/400895",
}
---@type integer[]
local PREWARM_TARGETS = { 128, 96, 32, 20, 48, 28, 20, 8, 3, 3, 2, 2, 2, 2, 2 }
local SKILL_BUFFER_WINDOW_S, SKILL_NEAR_PICKUP_SQ = 0.150, 4.0 * 4.0
local BANNER_KILL_DURATION_S = 1.60
local KILL_STREAK_TEXT = {
  "淘汰对手！", "2 连杀！", "3 连杀！", "4 连杀！", "5 连杀！",
  "6 连杀！", "7 连杀！", "8 连杀！", "9 连杀！", "10+ 连杀！",
}
local BANNER_KILL_BG = { 24, 118, 72, 230 }
local BANNER_DEATH_BG = { 176, 44, 40, 236 }
local DEATH_CAUSE_TEXT = UiKit.RevivePanel.DEATH_CAUSE_TEXT
local ArenaView = ArenaViewApi.ArenaView
local DEV_GM_CHANNEL, LayoutUtil = Kernel.DevConfig.GM_CHANNEL, UiKit.LayoutUtil
local valid_resolution = LayoutUtil.valid_resolution
-- 进入战斗时隐藏不需要的原生 CoreGui 操控控件；仅原生摇杆由 HUD 模式按需显隐，JumpButton 连同其余动作/复位按钮全模式永久禁用。
local DISABLED_CORE_GUI = {
  "JumpButton", "RollButton", "RushButton", "LiftButton", "BattleButton", "ResetButton",
}
local ALIGN_H, ALIGN_V = { center = "Center", right = "Right" }, { top = "Top", bottom = "Bottom" }
local DEFAULT_MESH_SPEC = { size = { x = 1, y = 1, z = 1 }, pivot = "center", tint1 = { r = 255, g = 255, b = 255 } }
local PickupPose = ArenaViewApi.PickupPose

local function is_finite(v) return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge end

local function get_service(name)
  if game == nil or type(game.GetService) ~= "function" then return nil end
  local ok, svc = pcall(game.GetService, game, name)
  return ok and svc or nil
end

local function is_studio_run(run_service)
  if run_service == nil then return false end
  local ok, value = pcall(function() return run_service:IsStudio() end)
  return ok and value == true
end

local function safe_connect(sig, cb)
  if sig == nil or sig.Connect == nil then return nil end
  local ok, conn = pcall(sig.Connect, sig, function(...) pcall(cb, ...) end)
  return ok and conn or nil
end

local function safe_release(obj)
  local fn = obj ~= nil and (obj.Disconnect or obj.RemoveFromParent or obj.Destroy or obj.dispose) or nil
  if fn == nil then return true end
  local ok, res, err = pcall(fn, obj)
  if not ok then return false, tostring(res) end
  if res == false then return false, err or "release_failed" end
  return true
end

local function retain(list, rel, res)
  if res ~= nil then list[#list + 1], list[#list + 2] = rel, res end
  return res
end

local function release_all(list)
  local all_ok, first_err, keep, n = true, nil, {}, #list
  for i = n, 2, -2 do
    local rel, res = list[i - 1], list[i]
    local ok, done, err = pcall(rel, res)
    if not (ok and done ~= false) then
      all_ok = false
      keep[i - 1], keep[i] = rel, res
      if first_err == nil then
        if not ok then first_err = tostring(done)
        elseif type(err) == "string" and #err > 0 then first_err = err
        elseif type(done) == "string" and #done > 0 then first_err = done
        else first_err = "release_failed" end
      end
    end
  end
  for i = n, 2, -2 do list[i - 1], list[i] = nil, nil end
  if not all_ok then
    for i = 1, n, 2 do
      if keep[i] ~= nil then list[#list + 1], list[#list + 2] = keep[i], keep[i + 1] end
    end
  end
  return all_ok, first_err
end

local function resolve_world(need_cam)
  local w = World
  if need_cam and w ~= nil and w.CurrentCamera ~= nil then return w.CurrentCamera end
  if not need_cam and w ~= nil and type(w.CreateUnit) == "function" then return w end
  local svc = get_service("World")
  if need_cam then return svc ~= nil and svc.CurrentCamera or nil end
  return (svc ~= nil and type(svc.CreateUnit) == "function") and svc or w
end

local function read_lp(players, want_uid)
  local lp = players.LocalPlayer
  if lp == nil then return nil end
  if want_uid then return lp.UserId end
  return lp.PlayerGui ~= nil and lp.PlayerGui.EuiManager or nil
end

local function resolve_player(want_uid)
  local players = get_service("Players")
  if players == nil then return nil end
  ---@type boolean, unknown
  local ok, val = pcall(read_lp, players, want_uid)
  return ok and val or nil
end

local function resolve_ui_root()
  ---@type table?
  local mgr = resolve_player(false)
  if mgr == nil then return nil, "eui_manager_unavailable" end
  local ok, root = pcall(function() return mgr:GetRootNode() end)
  if not ok or root == nil then return nil, "ui_root_unavailable" end
  return root
end

---@return number?, number?
local function read_device_resolution()
  ---@type table?
  local mgr = resolve_player(false)
  if mgr == nil or type(mgr.GetDeviceResolution) ~= "function" then return nil, nil end
  local ok, res = pcall(mgr.GetDeviceResolution, mgr)
  if not ok or res == nil or not valid_resolution(res.x) or not valid_resolution(res.y) then return nil, nil end
  return res.x, res.y
end

local function resolve_local_account_id()
  local uid = resolve_player(true)
  local id = uid ~= nil and tostring(uid) or ""
  return #id > 0 and Kernel.AccountToken.encode(id) or nil
end

-- 面板层只下发 RGBA 表；引擎颜色构造只允许发生在宿主适配层。
local function to_color(c)
  return (type(c) == "table" and Color and Color.New) and Color.New(c[1], c[2], c[3], c[4] or 255) or nil
end

-- 九宫格安全钳制：上+下 必须小于高度，左+右 必须小于宽度，否则贴图折叠爆裂。
local function to_stretch(s, w, h)
  if type(s) ~= "table" or Vector4 == nil or Vector4.New == nil then return nil end
  local mv, mh = math.max(0, math.floor(h * 0.4)), math.max(0, math.floor(w * 0.4))
  return Vector4.New(math.min(s.top or 0, mv), math.min(s.bottom or 0, mv),
    math.min(s.left or 0, mh), math.min(s.right or 0, mh))
end

local function write_raw(node, field, ctor, a, b, c, d)
  if ctor == nil then
    node[field] = a
    return
  end
  node[field] = ctor(a, b, c, d)
end

-- 引擎 setter 可重入。同一属性以最后一次请求为准，只有成功写入的值可以跳过。
local function apply_field(slot)
  local fac = slot.adapter._factory
  local session = not fac._dedicated_panel and fac._session
  repeat
    if fac._disposed or fac._writes_stopped then
      if session then session.pending_controls[slot] = nil end
      return false
    end
    local revision, previous = slot.revision, slot.writing
    slot.writing = revision
    local ok = pcall(write_raw, slot.adapter._node, slot.field, slot.ctor, slot.a, slot.b, slot.c, slot.d)
    slot.writing = previous
    slot.clean = ok and revision == slot.revision
  until revision == slot.revision
  if session then
    if slot.clean then
      session.pending_controls[slot] = nil
    else
      session.pending_controls[slot] = session.control_pass
    end
  end
  return slot.clean
end

local function write_ui(ad, field, ctor, a, b, c, d)
  local fac = ad._factory
  if fac._disposed or fac._writes_stopped then return false end
  -- 面板由 PanelBase 按方法去重。父级重排和触摸反馈还会直接写坐标与颜色。
  if fac._dedicated_panel and field ~= "Position" and field ~= "Color" then
    return (pcall(write_raw, ad._node, field, ctor, a, b, c, d))
  end
  local slot = ad._fields[field]
  if not slot then
    slot = { adapter = ad, field = field, revision = 0 }
    ad._fields[field] = slot
  end
  if slot.ctor ~= ctor or slot.a ~= a or slot.b ~= b or slot.c ~= c or slot.d ~= d then
    slot.ctor, slot.a, slot.b, slot.c, slot.d = ctor, a, b, c, d
    slot.clean, slot.revision = false, slot.revision + 1
  end
  if slot.clean or slot.writing == slot.revision then return true end
  return apply_field(slot)
end

local function write_rgba(ad, field, c)
  if type(c) ~= "table" or Color == nil or Color.New == nil then return nil end
  return write_ui(ad, field, Color.New, c[1], c[2], c[3], c[4] or 255)
end

local function copy_rgba(c)
  if type(c) ~= "table" then return nil end
  local r, g, b, a = c[1], c[2], c[3], c[4] or 255
  return (type(r) == "number" and type(g) == "number" and type(b) == "number" and type(a) == "number")
    and { r, g, b, a } or nil
end

local function apply_btn_color(ad, rgba)
  if rgba == nil or Color == nil or Color.New == nil then return true end
  return write_rgba(ad, "Color", rgba)
end

---统一 EUI 节点与按钮适配器：
---SE 实测约束（2026-12）：`EUIButton.ButtonText` 在 11081 上不渲染且 `EUIButton` 不渲染子节点，
---按钮一律走「EUIImage 色块 + 子 EUITextLabel」。
---@class ClientEuiNode
---@field _factory ClientEuiUiFactory
---@field _node table
---@field _parent_adapter ClientEuiNode?
---@field _children ClientEuiNode[]?
---@field _label ClientEuiNode?
---@field _is_button boolean?
---@field _fill_parent boolean?
---@field _disabled boolean?
---@field _normal_rgba table?
---@field _press_rgba table?
---@field _disable_rgba table?
---@field _stretch table?
---@field _fields table<string, table>
local UiNode = {}
UiNode.__index = UiNode

-- 统一逻辑左上原点换算为引擎左下原点：顶层节点相对屏高，容器子节点相对父容器高。
local function apply_position(ad)
  if ad._parent_adapter and ad._parent_adapter._list then return true end
  local parent, layout = ad._parent_adapter, ad._factory._layout
  local ch = parent ~= nil and parent._height or (layout ~= nil and layout.height or 0)
  local x, y = ad._logical_x, ad._logical_y
  if ch > 0 then y = ch - y - ad._height end
  return write_ui(ad, "Position", Vector2.New, x, y)
end

function UiNode:set_position(x, y)
  self._logical_x, self._logical_y = x, y
  return apply_position(self)
end

function UiNode:set_size(w, h)
  self._width, self._height = w, h
  local ok = write_ui(self, "Size", Vector2.New, w, h)
  if self._stretch ~= nil and Vector4 ~= nil and Vector4.New ~= nil then
    -- SE 的 StretchArea 默认按比例解释，Token 的九宫格边距使用像素。
    ok = write_ui(self, "StretchAreaPercentEnabled", nil, false)
      and write_ui(self, "StretchArea", to_stretch, self._stretch, w, h) and ok
  end
  ok = apply_position(self) == true and ok
  if self._children ~= nil then
    for i = 1, #self._children do
      local c = self._children[i]
      -- 铺满父容器的子节点（按钮文字标签）必须跟随父级尺寸，否则重排后文字框与按钮底板脱节。
      if c._fill_parent then
        ok = c:set_size(w, h) == true and ok
      else
        ok = apply_position(c) == true and ok
      end
    end
  end
  return ok
end

for method, spec in pairs({
  set_text = { "Text", true }, set_font_size = { "FontSize", true },
  set_image = { "Image" }, set_text_color = { "TextColor", true, true },
}) do
  local field, fwd, is_col = spec[1], spec[2], spec[3]
  UiNode[method] = function(self, value)
    if fwd and self._is_button then
      if self._label == nil then return nil end
      return self._label[method](self._label, value)
    end
    if is_col then return write_rgba(self, field, value) end
    return write_ui(self, field, nil, value)
  end
end

function UiNode:set_visible(v)
  local ok = write_ui(self, "Visible", nil, v)
  return (self._label == nil or self._label:set_visible(v)) and ok
end

function UiNode:set_enabled(v)
  return write_ui(self, "Enabled", nil, v)
end

function UiNode:set_disabled(dis)
  if not self._is_button then return write_ui(self, "TouchEnabled", nil, dis ~= true) end
  self._disabled = dis == true
  local ok = write_ui(self, "TouchEnabled", nil, not self._disabled)
  return apply_btn_color(self, self._disabled and self._disable_rgba or self._normal_rgba) and ok
end

function UiNode:set_rgba(rgba)
  if not self._is_button then return write_rgba(self, "Color", rgba) end
  local copied = copy_rgba(rgba)
  if copied == nil then return end
  self._normal_rgba = copied
  if not self._disabled then return apply_btn_color(self, copied) end
end

function UiNode:set_color(r, g, b)
  if Color == nil or Color.New == nil then return nil end
  return write_ui(self, "Color", Color.New, r, g, b, 255)
end

function UiNode:on_click(cb) return self._factory:connect(self._node.OnClicked, cb) end

function UiNode:on_touch_began(cb) return self._factory:connect(self._node.OnTouchBegan, cb) end

function UiNode:on_touch_ended(cb) return self._factory:connect(self._node.OnTouchEnded, cb) end

---@class ClientEuiUiFactory
---@field _parent unknown
---@field _world table
---@field _layout { width: number, height: number }
---@field layout_frame ClientUiLayoutFrame?
---@field layout_preferences SpokeState?
---@field right_joystick ClientEuiNode?
---@field change_preferences fun(value: table)?
---@field _cleanups unknown[]
---@field _session ClientBootstrapSession?
---@field _slot_key string?
---@field _dedicated_panel boolean?
---@field _disposed boolean?
---@field _writes_stopped boolean?
local EuiUiFactory = {}
EuiUiFactory.__index = EuiUiFactory

local function guard_retain(self, res)
  if self._disposed then
    safe_release(res)
    return nil
  end
  return retain(self._cleanups, safe_release, res)
end

function EuiUiFactory:connect(sig, cb)
  if self._disposed then error("ui_factory_disposed", 2) end
  return guard_retain(self, safe_connect(sig, cb))
end

function EuiUiFactory:_create_unit(unit_type, values)
  if self._disposed then error("ui_factory_disposed", 2) end
  if self._world == nil or type(self._world.CreateUnit) ~= "function" then return nil end
  local ok, node = pcall(self._world.CreateUnit, self._world, unit_type, values)
  return ok and guard_retain(self, node) or nil
end

local function create_unit_node(fac, unit_type, name, opts, def_z, values, col, tcol, stretch)
  opts = type(opts) == "table" and opts or {}
  local p_opt = opts.parent
  local p_node, p_ad = p_opt or fac._parent, nil
  if type(p_opt) == "table" and p_opt._node ~= nil then p_node, p_ad = p_opt._node, p_opt end
  values.Name, values.Parent, values.Anchor, values.Visible = name, p_node, Vector2.New(0, 0), false
  values.LocalZOrder, values.Position, values.Size = opts.z_order or def_z, Vector2.New(0, 0), Vector2.New(0, 0)
  if col ~= nil then values.Color = to_color(col) end
  if tcol ~= nil then values.TextColor = to_color(tcol) end
  if type(stretch) == "table" then values.StretchAreaPercentEnabled = false end
  local node = fac:_create_unit(unit_type, values)
  if node == nil then return nil end
  local ad = setmetatable({
    _factory = fac, _node = node, _parent_adapter = p_ad, _list = unit_type == "EUIListView",
    _logical_x = 0, _logical_y = 0, _width = 0, _height = 0, _fields = {}, _stretch = stretch,
  }, UiNode)
  if p_ad ~= nil then
    p_ad._children = p_ad._children or {}
    p_ad._children[#p_ad._children + 1] = ad
  end
  return ad
end

function EuiUiFactory:create_container(name, opts)
  if not (opts and opts.scroll) then return create_unit_node(self, "EUILayout", name, opts, T.Z.HUD_BG, {}) end
  local direction = Enums and Enums.EUIScrollDirection
  return create_unit_node(self, "EUIListView", name, opts, T.Z.MODAL_CONTENT, {
    ScrollDirection = direction and direction.Vertical, ScrollEnabled = true, ClippingEnabled = true,
    TouchEnabled = true, BounceEnabled = false, ItemsMargin = 0, BackgroundOpacity = 0,
  })
end

function UiNode:reset_scroll()
  if self._node.ScrollToPercent then return pcall(self._node.ScrollToPercent, self._node, 0, 0, false) end
  return true
end

function EuiUiFactory:create_label(name, opts)
  local o, E = type(opts) == "table" and opts or {}, Enums
  local ah, av, ft = E and E.EUITextHorizontalAlignment, E and E.EUITextVerticalAlignment, E and E.TextFontType
  return create_unit_node(self, "EUITextLabel", name, o, T.Z.MODAL_CONTENT, {
    Text = o.text or "", FontSize = o.font_size or 16, TouchEnabled = false, SwallowTouchEnabled = false,
    Font = ft and (o.bold == true and ft.YUANTI_BOLD or ft.YUANTI_REGULAR) or nil,
    TextHorizontalAlignment = ah and ah[ALIGN_H[o.align_h] or "Left"] or nil,
    TextVerticalAlignment = av and av[ALIGN_V[o.align_v] or "Center"] or nil,
  }, nil, o.color or { 255, 255, 255, 255 })
end

function EuiUiFactory:create_image(name, opts)
  opts = type(opts) == "table" and opts or {}
  local touch = opts.touch_enabled == true
  return create_unit_node(self, "EUIImage", name, opts, T.Z.MODAL_CONTENT, {
    Image = opts.image or "", TouchEnabled = touch, SwallowTouchEnabled = touch and (opts.swallow_touch ~= false),
    Opacity = type(opts.opacity) == "number" and opts.opacity or nil,
  }, opts.color, nil, opts.stretch)
end

function EuiUiFactory:create_clipping(name, opts)
  opts = type(opts) == "table" and opts or {}
  return create_unit_node(self, "EUIClippingNode", name, opts, T.Z.HUD_ACCENT, {
    ClippingImage = opts.image or T.ASSET.CIRCLE,
    AlphaThreshold = type(opts.alpha_threshold) == "number" and opts.alpha_threshold or 0.05,
    Inverted = opts.inverted == true, ClippingEnabled = opts.enabled ~= false,
    TouchEnabled = false, SwallowTouchEnabled = false,
  })
end

function EuiUiFactory:create_button(name, opts)
  opts = type(opts) == "table" and opts or {}
  local C, img, stretch = T.COLOR, opts.image or T.ASSET.ROUND_RECT, opts.stretch
  if stretch == nil and img == T.ASSET.ROUND_RECT then stretch = T.STRETCH.BUTTON end
  local dis_f, norm = opts.disabled == true, opts.color or C.BTN_BLUE
  local press, dis = opts.press_color or opts.color or C.BTN_BLUE_PRESS, opts.disable_color or C.BTN_DISABLED
  local app = dis_f and dis or norm
  local ad = create_unit_node(self, "EUIImage", name, opts, T.Z.MODAL_CONTENT,
    { Image = img, TouchEnabled = not dis_f, SwallowTouchEnabled = true }, app, nil, stretch)
  if ad == nil then return nil end
  ad._is_button, ad._disabled = true, dis_f
  ad._fields.Color = {
    adapter = ad, field = "Color", ctor = Color and Color.New, clean = true, revision = 0,
    a = app[1], b = app[2], c = app[3], d = app[4] or 255,
  }
  ad._normal_rgba, ad._press_rgba, ad._disable_rgba = copy_rgba(norm), copy_rgba(press), copy_rgba(dis)
  local lbl = self:create_label(name .. "_text", {
    parent = ad, text = opts.text or "", color = opts.text_color or C.BTN_BLUE_TEXT,
    bold = opts.bold ~= false, font_size = opts.font_size or T.FONT_SIZE.BUTTON,
    align_h = "center", align_v = "center", z_order = opts.z_order or T.Z.MODAL_CONTENT,
  })
  if lbl ~= nil then lbl._fill_parent, ad._label = true, lbl end
  self:connect(ad._node.OnTouchBegan, function() if not ad._disabled then apply_btn_color(ad, ad._press_rgba) end end)
  self:connect(ad._node.OnTouchEnded, function()
    apply_btn_color(ad, ad._disabled and ad._disable_rgba or ad._normal_rgba)
  end)
  return ad
end

function EuiUiFactory:set_layout_size(w, h)
  if valid_resolution(w) and valid_resolution(h) then self._layout.width, self._layout.height = w, h end
end

function EuiUiFactory:_stop_panel_writes() self._writes_stopped = true end

function EuiUiFactory:dispose()
  self._disposed, self._writes_stopped = true, true
  return release_all(self._cleanups)
end

function EuiUiFactory:_flush_panel() if self._session and self._slot_key then flush_control(self._session) end end

local function mark_sync(s, only_modal)
  s[only_modal and "modal_recheck" or "reconcile_dirty"] = true
  s.sync_rev:set(s.sync_rev:now() + 1)
end

function EuiUiFactory:_panel_projected()
  if self._session ~= nil and self._session.project_modal then mark_sync(self._session, true) end
end

local function new_ui_factory(parent, world, w, h, session, slot_key, dedicated)
  return setmetatable({
    _parent = parent, _world = world, _layout = { width = w, height = h }, _cleanups = {},
    _session = session, _slot_key = slot_key, _dedicated_panel = dedicated,
  }, EuiUiFactory)
end

function EuiUiFactory:_for_panel()
  if self._disposed then error("ui_factory_disposed", 2) end
  if self._dedicated_panel then return self end
  local l = self._layout
  return retain(self._cleanups, EuiUiFactory.dispose,
    new_ui_factory(self._parent, self._world, l.width, l.height, self._session, self._slot_key, true))
end

local function set_mesh_default_skin(unit, id)
  if unit.SetRenderMeshWithDefaultSkin(unit, id) == false then return false end
  -- SE 实测对不存在的 mesh 不抛错，而是写入 official://skin/0 占位皮肤；SkinId 读取异常同样视为装载失败。
  return unit.SkinId ~= "official://skin/0"
end

-- 探测缓存以 Vector3.New 引用为键：引擎全局不变时只探测一次，测试替换构造器时会重新探测。
---@type function?
local probed_v3_new, v3_writable = nil, false

local function new_vec3(x, y, z)
  if Vector3 == nil or type(Vector3.New) ~= "function" then return nil end
  local ok, vec = pcall(Vector3.New, x, y, z)
  return ok and vec or nil
end

local function probe_v3(v)
  v.x = 1
  return v.x == 1
end

-- 分量可写时就地覆写预分配向量避免逐帧分配；Issue #47 只读值对象回退为构造新 Vector3。
local function write_vec3(vec, x, y, z)
  if Vector3 == nil or type(Vector3.New) ~= "function" then return nil end
  if probed_v3_new ~= Vector3.New then
    probed_v3_new, v3_writable = Vector3.New, false
    local probe = new_vec3(0, 0, 0)
    if probe ~= nil then
      ---@type boolean, unknown
      local ok, m = pcall(probe_v3, probe)
      v3_writable = ok and m == true
    end
  end
  if v3_writable and vec ~= nil then
    vec.x, vec.y, vec.z = x, y, z
    return vec
  end
  return new_vec3(x, y, z)
end

---@class ClientWorldRenderHandle
---@field _factory ClientWorldRenderFactory
---@field _applied_mesh_id string?
---@field _anim_index integer?
---@field _anim_cal table?
---@field _anim_x number?
---@field _anim_z number?
---@field _anim_eid integer?
---@field _pivot_to function?
---@field _unit_rot_dirty boolean[]
---@field _halo_unit table?
local WorldRenderHandle = {}
WorldRenderHandle.__index = WorldRenderHandle

local function pos1(v) return (type(v) == "number" and v > 0) and v or 1 end

local function try_mesh(unit, id)
  if type(id) ~= "string" or id == "" then return false end
  local ok, loaded = pcall(set_mesh_default_skin, unit, id)
  return ok and loaded == true
end

---@type fun(u: table): boolean
local destroy_raw_unit
---@type fun(fac: ClientWorldRenderFactory, u: table, pos: unknown, scale: unknown, mesh_id: string?, rot_dirty: boolean?): boolean
local release_unit_to_pool
---@type fun(fac: ClientWorldRenderFactory, mesh_id: string?): table?
local acquire_pooled_unit

local function clear_pickup_halo(self, raw_destroy)
  local hu = self._halo_unit
  if hu == nil then return true end
  local ok
  if raw_destroy then
    ok = destroy_raw_unit(hu)
  else
    ok = release_unit_to_pool(self._factory, hu, self._halo_pos, self._halo_scale, self._halo_mesh_id, self._halo_rot_dirty)
  end
  if ok then
    self._halo_unit, self._halo_pos, self._halo_scale, self._halo_mesh_id = nil, nil, nil, nil
    self._halo_rot_dirty, self._halo_x, self._halo_z, self._halo_d = false, nil, nil, nil
    self._halo_r, self._halo_g, self._halo_b, self._halo_alpha = nil, nil, nil, nil
  end
  return ok
end

local function sync_pickup_halo(self, desc, us, defer_show)
  local mesh_id, diam_m, color, height_m, thick_m, alpha = PickupPose.resolve_halo(desc.kind, desc.appearance_key)
  if mesh_id == nil or diam_m == nil or color == nil or height_m == nil or thick_m == nil or alpha == nil then
    clear_pickup_halo(self, false)
    return
  end
  local specs = ArenaViewApi.Config.MESH_SPECS
  local spec = (specs ~= nil and specs[mesh_id]) or DEFAULT_MESH_SPEC
  local sz_t = spec.size
  local bx, by, bz = pos1(sz_t and sz_t.x), pos1(sz_t and sz_t.y), pos1(sz_t and sz_t.z)
  local px, py, pz = (desc.x_m or 0) * us, height_m * us, (desc.y_m or 0) * us
  local sx, sy, sz = diam_m * us / bx, thick_m * us / by, diam_m * us / bz
  local fac, hu, fresh = self._factory, self._halo_unit, false
  if hu == nil then
    local pooled = acquire_pooled_unit(fac, mesh_id)
    if pooled ~= nil then
      hu = pooled.unit
      self._halo_unit, self._halo_pos, self._halo_scale = hu, pooled.pos, pooled.scale
      self._halo_mesh_id, self._halo_rot_dirty = pooled.mesh_id, pooled.rot_dirty == true
      fresh = true
    else
      local pos, scale = new_vec3(px, py, pz), new_vec3(sx, sy, sz)
      local ok, u = pcall(fac._world.CreateUnit, fac._world, "RenderUnit", {
        Position = pos, Scale = scale, ModelVisible = false, ModelAlpha = alpha,
        UseSkinList = false, CastShadow = false, IsStaticOptimization = false, Parent = fac._parent,
      })
      if not ok or u == nil then return end
      fac._create_unit_count = (fac._create_unit_count or 0) + 1
      fac._pool_misses = (fac._pool_misses or 0) + 1
      if not try_mesh(u, mesh_id) then
        destroy_raw_unit(u)
        return
      end
      hu = u
      self._halo_unit, self._halo_pos, self._halo_scale = hu, pos, scale
      self._halo_mesh_id, self._halo_rot_dirty = mesh_id, false
      fresh = true
    end
  end
  local skill = T.SKILLS[desc.pickup_kind]
  local red, green, blue = color.r, color.g, color.b
  if skill then red, green, blue = skill.color[1], skill.color[2], skill.color[3] end
  if fresh or self._halo_r ~= red or self._halo_g ~= green or self._halo_b ~= blue then
    pcall(write_raw, hu, "ModelColor1", nil, Color3.FromRGB(red, green, blue))
    self._halo_r, self._halo_g, self._halo_b = red, green, blue
  end
  if fresh or self._halo_alpha ~= alpha then
    pcall(write_raw, hu, "ModelAlpha", nil, alpha)
    self._halo_alpha = alpha
  end
  local pos_changed = fresh or self._halo_rot_dirty or self._halo_x ~= px or self._halo_z ~= pz
  local scale_changed = fresh or self._halo_d ~= diam_m
  if pos_changed or scale_changed then
    if self._halo_rot_dirty then
      local cf_new = fac._cframe12_new
      if cf_new ~= nil and type(hu.PivotTo) == "function" then
        pcall(hu.PivotTo, hu, cf_new(px, py, pz, 1, 0, 0, 0, 1, 0, 0, 0, 1))
      end
      self._halo_rot_dirty = false
    end
    if pos_changed then
      local pos = write_vec3(self._halo_pos, px, py, pz)
      if pos ~= nil then
        hu.Position = pos
        self._halo_pos, self._halo_x, self._halo_z = pos, px, pz
      end
    end
    if scale_changed then
      local scale = write_vec3(self._halo_scale, sx, sy, sz)
      if scale ~= nil then
        hu.Scale = scale
        self._halo_scale, self._halo_d = scale, diam_m
      end
    end
  end
  if fresh and not defer_show then pcall(write_raw, hu, "ModelVisible", nil, true) end
end

local function register_animated(handle)
  if handle._anim_index ~= nil then return end
  local list = handle._factory._animated_handles
  if list == nil then return end
  local idx = #list + 1
  list[idx], handle._anim_index = handle, idx
end

local function unregister_animated(handle)
  local idx = handle._anim_index
  if idx == nil then return end
  local list = handle._factory._animated_handles
  if list ~= nil then
    local last_idx = #list
    local last = list[last_idx]
    list[idx], list[last_idx] = last, nil
    if last ~= nil and last ~= handle then last._anim_index = idx end
  end
  handle._anim_index = nil
end

function WorldRenderHandle:_set_scale_only(idx, unit, sx, sy, sz)
  local c = self._last_transforms[idx]
  if c.sx == sx and c.sy == sy and c.sz == sz then return end
  local scale = write_vec3(self._scales[idx], sx, sy, sz)
  if scale == nil then error("vector3_construct_failed") end
  self._scales[idx] = scale
  unit.Scale = scale
  c.sx, c.sy, c.sz = sx, sy, sz
end

function WorldRenderHandle:_apply_pickup_pose(time_s)
  local cal, u = self._anim_cal, self._units[1]
  if cal == nil or u == nil then return end
  local ax, az, eid = self._anim_x or 0, self._anim_z or 0, self._anim_eid
  if self._last_anim_time == time_s and self._last_anim_x == ax
    and self._last_anim_z == az and self._last_anim_eid == eid then
    return
  end
  local fac = self._factory
  local tx, ty, tz, r00, r01, r02, r10, r11, r12, r20, r21, r22 = PickupPose.evaluate_motion(
    time_s, eid, ax, az, cal, fac._meters_to_units
  )
  local cf_new, pivot_to = fac._cframe12_new, self._pivot_to
  if cf_new ~= nil and pivot_to ~= nil then
    pivot_to(u, cf_new(tx, ty, tz, r00, r01, r02, r10, r11, r12, r20, r21, r22))
    if self._unit_rot_dirty ~= nil then self._unit_rot_dirty[1] = true end
  else
    local pos = write_vec3(self._positions[1], tx, ty, tz)
    if pos == nil then error("vector3_construct_failed") end
    self._positions[1] = pos
    u.Position = pos
  end
  local c = self._last_transforms[1]
  c.x, c.y, c.z = tx, ty, tz
  self._last_anim_time, self._last_anim_x, self._last_anim_z, self._last_anim_eid = time_s, ax, az, eid
end

function WorldRenderHandle:_set_transform(idx, unit, px, py, pz, sx, sy, sz)
  local rot_dirty = self._unit_rot_dirty ~= nil and self._unit_rot_dirty[idx] == true
  local c = self._last_transforms[idx]
  local pos_changed = rot_dirty or c.x ~= px or c.y ~= py or c.z ~= pz
  local scale_changed = c.sx ~= sx or c.sy ~= sy or c.sz ~= sz
  if not pos_changed and not scale_changed then return end
  if rot_dirty then
    -- 对象池跨类型复用时清零前序 PivotTo 写入的旋转，防止地面圆环/蛇身继承 28 度拾取物倾角。
    local cf_new = self._factory._cframe12_new
    if cf_new ~= nil and type(unit.PivotTo) == "function" then
      pcall(unit.PivotTo, unit, cf_new(px, py, pz, 1, 0, 0, 0, 1, 0, 0, 0, 1))
    end
    self._unit_rot_dirty[idx] = false
  end
  if pos_changed then
    local pos = write_vec3(self._positions[idx], px, py, pz)
    if pos == nil then error("vector3_construct_failed") end
    self._positions[idx] = pos
    unit.Position = pos
    c.x, c.y, c.z = px, py, pz
  end
  if scale_changed then
    local scale = write_vec3(self._scales[idx], sx, sy, sz)
    if scale == nil then error("vector3_construct_failed") end
    self._scales[idx] = scale
    unit.Scale = scale
    c.sx, c.sy, c.sz = sx, sy, sz
  end
end

local SceneSkills = {}

function SceneSkills.build(factory, manager, slot_id)
  local name, size = "skill_scene_" .. slot_id, UiKit.Layout.SCENE_SKILL_SIZE
  local pos = new_vec3(0, 0, 0)
  local root = assert(manager:CreateSceneNodeAtPosition(pos, {
    Name = name, Visible = false, TouchEnabled = false, SwallowTouchEnabled = false,
    AutoScaleEnabled = false,
  }), name)
  retain(factory._cleanups, safe_release, root)
  root.Anchor = Vector2.New(0.5, 0)
  root.Size = Vector2.New(size, size)
  local icon = assert(factory:create_image(name .. "_icon", {
    parent = root, image = T.ASSET.CIRCLE, color = T.COLOR.TINT_WHITE, z_order = T.Z.HUD_ACCENT,
  }), name .. "_icon")
  assert(icon:set_size(size, size) and icon:set_visible(true), name .. "_icon")
  local marks = {}
  for index = 1, T.SKILL_MARK_COUNT do
    local mark_name = name .. "_icon_mark_" .. index
    marks[index] = assert(factory:create_image(mark_name, {
      parent = icon, image = T.ASSET.BLOCK, z_order = T.Z.HUD_ACCENT + index,
    }), mark_name)
  end
  return { root = root, pos = pos, icon = icon, marks = marks }
end

function SceneSkills.create(pool)
  local slot_id = (pool.next_id or 0) + 1
  pool.next_id = slot_id
  local factory = new_ui_factory(nil, pool.world, 0, 0)
  local ok, slot = pcall(SceneSkills.build, factory, pool.manager, slot_id)
  if not ok then
    local disposed, derr = factory:dispose()
    if not disposed then retain(pool.cleanups, EuiUiFactory.dispose, factory) end
    print("场景技能图标创建失败，保留模型: " .. tostring(slot) .. (disposed and "" or ("（释放待重试：" .. tostring(derr) .. "）")))
    return nil
  end
  pool.count = pool.count + 1
  retain(pool.cleanups, EuiUiFactory.dispose, factory)
  return slot
end

function SceneSkills.release(handle)
  local slot = handle._skill_scene
  if not slot then return end
  slot.root.Visible = false
  local free = handle._factory._scene_skills.free
  free[#free + 1], handle._skill_scene = slot, nil
end

function SceneSkills.paint(slot, spec)
  if not slot.icon:set_image(spec.icon) then return false end
  for index, node in ipairs(slot.marks) do
    local layer = spec.marks[index]
    if layer then
      local left, top, width, height = UiKit.Layout.skill_mark_rect(layer, UiKit.Layout.SCENE_SKILL_SIZE)
      if not (node:set_image(layer[1]) and node:set_rgba(layer[2])
        and node:set_size(width, height) and node:set_position(left, top)) then return false end
    end
    if not node:set_visible(layer ~= nil) then return false end
  end
  return true
end

function SceneSkills.sync(handle, desc, units)
  local pool = handle._factory._scene_skills
  if not pool then return end
  local skill = desc.pickup_kind or desc.skill
  local spec = T.SKILLS[skill]
  if not spec then return SceneSkills.release(handle) end
  local slot = handle._skill_scene
  local show = not slot
  if not slot then
    slot = #pool.free > 0 and table.remove(pool.free) or nil
    if not slot then return end
    handle._skill_scene = slot
  end
  if slot.skill ~= skill then
    if not SceneSkills.paint(slot, spec) then
      slot.skill, slot.root.Visible = nil, false
      return
    end
    slot.skill, show = skill, true
  end
  local px, py, pz = desc.x_m * units, desc.height_m * units, desc.y_m * units
  if slot.x ~= px or slot.y ~= py or slot.z ~= pz then
    slot.pos = write_vec3(slot.pos, px, py, pz)
    slot.root.Position = slot.pos
    slot.x, slot.y, slot.z = px, py, pz
  end
  if show then slot.root.Visible = true end
end

function WorldRenderHandle:update(desc, defer_show)
  local mesh_ch, units, p, fb = false, self._units, desc.mesh_id, desc.fallback_mesh_id
  local unit_meshes = self._unit_meshes
  if p ~= self._mesh_id or fb ~= self._fallback_mesh_id or self._applied_mesh_id == nil then
    self._mesh_id, self._fallback_mesh_id, mesh_ch, self._applied_mesh_id = p, fb, true, nil
    for i = 1, #units do
      ---@type any
      local u = units[i]
      local cur_mesh = unit_meshes ~= nil and unit_meshes[i] or nil
      local got = nil
      if cur_mesh ~= nil and (cur_mesh == p or (p == nil and cur_mesh == fb)) then
        got = cur_mesh
      elseif u ~= nil and u.SetRenderMeshWithDefaultSkin ~= nil then
        got = try_mesh(u, p) and p or (fb ~= p and try_mesh(u, fb) and fb or nil)
        if unit_meshes ~= nil then unit_meshes[i] = got end
      end
      if self._applied_mesh_id == nil then self._applied_mesh_id = got end
    end
  end
  local app, specs = self._applied_mesh_id, ArenaViewApi.Config.MESH_SPECS
  local spec = (specs ~= nil and app ~= nil) and specs[app] or nil
  local tint1 = spec ~= nil and spec.tint1 or nil
  local want = desc.tint_color == true or desc.using_fallback == true or (app ~= nil and p ~= nil and app ~= p)
  local col, alpha = want and desc.color or tint1, desc.alpha or 1
  local r, g, b = col and col.r or 255, col and col.g or 255, col and col.b or 255
  local col_ch, alpha_ch, tint_ch = r ~= self._color_r or g ~= self._color_g or b ~= self._color_b,
    alpha ~= self._alpha, want ~= self._tint_active
  if mesh_ch or col_ch or alpha_ch or tint_ch then
    local c3 = ((want and (mesh_ch or col_ch or tint_ch))
      or (not want and self._tint_active == true and tint1 ~= nil)) and Color3.FromRGB(r, g, b) or nil
    self._color_r, self._color_g, self._color_b, self._alpha, self._tint_active = r, g, b, alpha, want
    for i = 1, #units do
      -- ADR-0004 实机约束：只写 ModelColor1；写 ModelColor2~4 会重载默认皮肤并抹掉槽 1 颜色。
      if c3 ~= nil then pcall(write_raw, units[i], "ModelColor1", nil, c3) end
      if mesh_ch or alpha_ch then pcall(write_raw, units[i], "ModelAlpha", nil, alpha) end
    end
  end
  local us, count = self._factory._meters_to_units, #units
  if desc.kind == "HeldSkill" or desc.kind == "Pickup" then SceneSkills.sync(self, desc, us) end
  local cal = PickupPose.resolve_calibration(desc.kind, desc.appearance_key)
  if cal ~= nil and count == 1 and (app == nil or app == cal.mesh_id) then
    local sc = cal.scale * us
    self:_set_scale_only(1, units[1], sc, sc, sc)
    self._anim_cal, self._anim_x, self._anim_z, self._anim_eid = cal, desc.x_m or 0, desc.y_m or 0, desc.entity_id
    register_animated(self)
    self:_apply_pickup_pose(self._factory._anim_time_s or 0)
    sync_pickup_halo(self, desc, us, defer_show)
    return
  end
  unregister_animated(self)
  clear_pickup_halo(self, false)
  self._anim_cal, self._last_anim_time = nil, nil
  spec = spec or DEFAULT_MESH_SPEC
  local sz_t = spec.size
  local bx, by, bz = pos1(sz_t and sz_t.x), pos1(sz_t and sz_t.y), pos1(sz_t and sz_t.z)
  local is_seg = desc.shape == "trail" or desc.shape == "line"
  local hm = desc.height_m or (is_seg and 0.5 or 0)
  local py = hm * us
  if is_seg then
    local wm, ox, oy = desc.width_m or desc.diameter_m or 0.45, desc.origin_x_m or desc.x_m or 0,
      desc.origin_y_m or desc.y_m or 0
    local tx, ty, sx, sy, sz = desc.target_x_m or ox, desc.target_y_m or oy, wm * us / bx, 0.35 * us / by, wm * us / bz
    for i = 1, count do
      local t = (i - 0.5) / count
      self:_set_transform(i, units[i], (ox + (tx - ox) * t) * us, py, (oy + (ty - oy) * t) * us, sx, sy, sz)
    end
    return
  end
  local sxm = desc.scale_x_m or desc.diameter_m or 1
  local sym, szm = desc.scale_y_m or desc.diameter_m or sxm, desc.scale_z_m or desc.diameter_m or sxm
  local sx, sy, sz
  if spec.pivot == "bottom" then
    -- 官方食物/道具模型为底部轴心：保持模型自然长宽比，底部对齐逻辑底面 height_m - diameter/2。
    local uni = math.max(sxm, sym, szm) * us / math.max(bx, by, bz)
    sx, sy, sz, py = uni, uni, uni, (hm - sym * 0.5) * us
  else
    local thick = (desc.shape == "ring" and sym >= sxm * 0.5) and (sxm * 0.18) or sym
    sx, sy, sz = sxm * us / bx, thick * us / by, szm * us / bz
  end
  if desc.kind == "SnakeHead" and count == 1 and desc.heading_rad ~= nil
    and self._factory._cframe12_new ~= nil and self._pivot_to ~= nil
  then
    local px, pz = (desc.x_m or 0) * us, (desc.y_m or 0) * us
    local heading = desc.heading_rad
    local bank_roll = math.max(-0.26, math.min(0.26, (desc.turn_lead_rad or 0) * 0.45))
    local c = self._last_transforms[1]
    self:_set_scale_only(1, units[1], sx, sy, sz)
    if c.x ~= px or c.y ~= py or c.z ~= pz or c.heading ~= heading or c.roll ~= bank_roll then
      -- 局部 +X 对齐前进向量 (cos h, 0, sin h)，绕局部前进轴 +X 侧倾须传入 RotX 参数位 (cb, sb)。
      local cb, sb = math.cos(bank_roll), math.sin(bank_roll)
      local tx, ty, tz, r00, r01, r02, r10, r11, r12, r20, r21, r22 = PickupPose.compose_cframe_components(
        px, py, pz, -heading, cb, sb, 1, 0, 0, 0, 0
      )
      self._pivot_to(units[1], self._factory._cframe12_new(tx, ty, tz, r00, r01, r02, r10, r11, r12, r20, r21, r22))
      if self._unit_rot_dirty ~= nil then self._unit_rot_dirty[1] = true end
      c.x, c.y, c.z, c.heading, c.roll = px, py, pz, heading, bank_roll
    end
    return
  end
  for i = 1, count do
    self:_set_transform(i, units[i], (desc.x_m or 0) * us, py, (desc.y_m or 0) * us, sx, sy, sz)
  end
end

destroy_raw_unit = function(u)
  if u == nil or u.Destroy == nil then return true end
  local ok, done = pcall(u.Destroy, u)
  return ok and done ~= false
end

local function evict_oldest_pooled_unit(fac)
  local buckets = fac._pool_buckets
  if buckets == nil then return end
  ---@type string?
  local oldest_key = nil
  ---@type integer?
  local oldest_idx = nil
  local oldest_seq = math.huge
  for key, list in pairs(buckets) do
    for i = 1, #list do
      local entry = list[i]
      if entry.seq < oldest_seq then
        oldest_key, oldest_idx, oldest_seq = key, i, entry.seq
      end
    end
  end
  if oldest_key == nil or oldest_idx == nil then return end
  local list = buckets[oldest_key]
  local evicted = table.remove(list, oldest_idx)
  fac._pool_size = math.max(0, (fac._pool_size or 1) - 1)
  fac._pool_evicts = (fac._pool_evicts or 0) + 1
  if not destroy_raw_unit(evicted.unit) then
    local failed = fac._pool_failed_destroy
    if failed == nil then
      failed = {}
      fac._pool_failed_destroy = failed
    end
    failed[#failed + 1] = evicted.unit
  end
end

release_unit_to_pool = function(fac, u, pos, scale, mesh_id, rot_dirty)
  if fac == nil or fac._disposing == true or type(mesh_id) ~= "string" or mesh_id == "" then
    return destroy_raw_unit(u)
  end
  -- SE 池化约束：不修改 Name（防 Duplicated UnitID revoking），仅隐藏并按同 mesh 桶复用。
  -- 回收入池即隐藏，借出时保持隐藏，待位姿、缩放与槽 1 染色全部写完后再显形。
  pcall(write_raw, u, "ModelVisible", nil, false)
  local buckets = fac._pool_buckets
  local bucket = buckets[mesh_id]
  if bucket == nil then
    bucket = {}
    buckets[mesh_id] = bucket
  end
  fac._pool_seq = (fac._pool_seq or 0) + 1
  bucket[#bucket + 1] = {
    unit = u, pos = pos, scale = scale, mesh_id = mesh_id, seq = fac._pool_seq, rot_dirty = rot_dirty == true,
    released_frame = fac._frame or 0,
  }
  fac._pool_size = (fac._pool_size or 0) + 1
  while fac._pool_size > (fac._pool_capacity or RENDER_POOL_CAPACITY) do
    evict_oldest_pooled_unit(fac)
  end
  return true
end

acquire_pooled_unit = function(fac, mesh_id)
  if fac == nil or fac._disposing == true or type(mesh_id) ~= "string" or mesh_id == "" then return nil end
  local buckets = fac._pool_buckets
  local bucket = buckets ~= nil and buckets[mesh_id] or nil
  local count = bucket ~= nil and #bucket or 0
  if count == 0 then return nil end
  -- 优先借出上一逻辑帧前已隐藏结算的实例，避开同帧退池即复用的引擎复制竞态；无隔帧库存时回退末尾实例保持零新建。
  local frame, picked = fac._frame or 0, nil
  for i = 1, count do
    if (bucket[i].released_frame or -1) < frame then
      picked = i
      break
    end
  end
  picked = picked or count
  local entry = bucket[picked]
  if picked == count then bucket[count] = nil else table.remove(bucket, picked) end
  fac._pool_size = math.max(0, (fac._pool_size or 1) - 1)
  fac._pool_hits = (fac._pool_hits or 0) + 1
  return entry
end

local function dispose_visual_pool(fac)
  fac._disposing = true
  local all_ok, first_err = true, nil
  if fac._scene_skills then
    local ok, err = release_all(fac._scene_skills.cleanups)
    if not ok then all_ok, first_err = false, err end
  end
  local buckets = fac._pool_buckets
  if buckets ~= nil then
    for key, list in pairs(buckets) do
      local rem = {}
      for i = 1, #list do
        local entry = list[i]
        if not destroy_raw_unit(entry.unit) then
          rem[#rem + 1] = entry
          all_ok = false
          first_err = first_err or "destroy_failed"
        else
          fac._pool_size = math.max(0, (fac._pool_size or 1) - 1)
        end
      end
      buckets[key] = #rem > 0 and rem or nil
    end
  end
  local failed = fac._pool_failed_destroy
  if failed ~= nil and #failed > 0 then
    local rem = {}
    for i = 1, #failed do
      if not destroy_raw_unit(failed[i]) then
        rem[#rem + 1] = failed[i]
        all_ok = false
        first_err = first_err or "destroy_failed"
      end
    end
    fac._pool_failed_destroy = rem
  end
  return all_ok, first_err
end

local function destroy_handle_raw(self)
  SceneSkills.release(self)
  unregister_animated(self)
  local halo_ok = clear_pickup_halo(self, true)
  self._anim_cal, self._last_anim_time = nil, nil
  local rem = {}
  for i = 1, #self._units do
    local u = self._units[i]
    if u ~= nil and not destroy_raw_unit(u) then rem[#rem + 1] = u end
  end
  self._units = rem
  if #rem == 0 then
    self._positions, self._scales, self._last_transforms, self._unit_meshes, self._pivot_to = {}, {}, {}, {}, nil
  end
  return #rem == 0 and halo_ok
end

function WorldRenderHandle:destroy()
  SceneSkills.release(self)
  unregister_animated(self)
  local halo_ok = clear_pickup_halo(self, false)
  self._anim_cal, self._last_anim_time = nil, nil
  local fac = self._factory
  local unit_meshes, rot_dirty = self._unit_meshes, self._unit_rot_dirty
  local rem, rem_pos, rem_scale, rem_mesh, rem_rot = {}, {}, {}, {}, {}
  for i = 1, #self._units do
    local u = self._units[i]
    if u ~= nil then
      local pos, sc = self._positions[i], self._scales[i]
      local mid = unit_meshes ~= nil and unit_meshes[i] or self._applied_mesh_id
      local rdirty = rot_dirty ~= nil and rot_dirty[i] == true
      if not release_unit_to_pool(fac, u, pos, sc, mid, rdirty) then
        local n = #rem + 1
        rem[n], rem_pos[n], rem_scale[n], rem_mesh[n], rem_rot[n] = u, pos, sc, mid, rdirty
      end
    end
  end
  self._units = rem
  if #rem == 0 then
    self._positions, self._scales, self._last_transforms, self._unit_meshes, self._unit_rot_dirty, self._pivot_to =
      {}, {}, {}, {}, {}, nil
  else
    self._positions, self._scales, self._unit_meshes, self._unit_rot_dirty = rem_pos, rem_scale, rem_mesh, rem_rot
  end
  return #rem == 0 and halo_ok
end

---@class ClientWorldRenderFactory
---@field _meters_to_units number
---@field _anim_time_s number
---@field _animated_handles ClientWorldRenderHandle[]
---@field _cframe12_new function?
---@field _create_unit_count integer?
---@field _pool_hits integer?
---@field _pool_misses integer?
---@field _pool_size integer?
---@field _pool_evicts integer?
---@field _successful_creates integer?
---@field _prewarm_idx integer?
---@field _prewarm_done boolean?
---@field _frame integer?
---@field create fun(self: ClientWorldRenderFactory, desc: table): ClientWorldRenderHandle?
---@field advance_clock fun(self: ClientWorldRenderFactory, dt: number)
---@field step_animations fun(self: ClientWorldRenderFactory, dt: number)
---@field step_prewarm fun(self: ClientWorldRenderFactory, dt: number)

local function read_world_time_s(world)
  if world == nil or type(world.GetServerTime) ~= "function" then return nil end
  local ok, t = pcall(world.GetServerTime, world)
  return (ok and type(t) == "number") and t or nil
end

local function step_visual_prewarm(fac, dt)
  if fac == nil or fac._disposing or fac._prewarm_done or (fac._successful_creates or 0) == 0 then return end
  if not is_finite(dt) or dt <= 0 or dt > PREWARM_MAX_FRAME_DT_S then return end
  local cap = fac._pool_capacity or RENDER_POOL_CAPACITY
  if (fac._pool_size or 0) >= cap then
    fac._prewarm_done = true
    return
  end
  local world, buckets = fac._world, fac._pool_buckets
  if world == nil or type(world.CreateUnit) ~= "function" or buckets == nil then
    fac._prewarm_done = true
    return
  end
  -- 仅在宿主提供墙钟计时器时执行时间切片预热，确保单帧耗时严格受 PREWARM_BUDGET_S 约束。
  local t0 = read_world_time_s(world)
  if t0 == nil then return end
  local specs, us = ArenaViewApi.Config.MESH_SPECS, fac._meters_to_units or M2U
  local idx = fac._prewarm_idx or 1
  local created = 0
  while idx <= #PREWARM_MESHES and created < PREWARM_MAX_PER_FRAME do
    if (fac._pool_size or 0) >= cap then
      fac._prewarm_done = true
      return
    end
    local mesh_id, target = PREWARM_MESHES[idx], PREWARM_TARGETS[idx]
    if mesh_id == nil or target == nil then break end
    local bucket = buckets[mesh_id]
    local cur = bucket ~= nil and #bucket or 0
    if cur >= target then
      idx = idx + 1
    else
      local spec = (specs ~= nil and specs[mesh_id]) or DEFAULT_MESH_SPEC
      local sz_t = spec.size
      local sx, sy, sz = us / pos1(sz_t and sz_t.x), us / pos1(sz_t and sz_t.y), us / pos1(sz_t and sz_t.z)
      local pos, scale = new_vec3(0, -100, 0), new_vec3(sx, sy, sz)
      local ok, u = pcall(world.CreateUnit, world, "RenderUnit", {
        Position = pos, Scale = scale, ModelVisible = false, ModelAlpha = 1,
        UseSkinList = false, CastShadow = false, IsStaticOptimization = false, Parent = fac._parent,
      })
      if not ok or u == nil then
        fac._prewarm_idx = idx
        return
      end
      fac._create_unit_count = (fac._create_unit_count or 0) + 1
      if not try_mesh(u, mesh_id) then
        destroy_raw_unit(u)
        idx = idx + 1
      else
        if bucket == nil then
          bucket = {}
          buckets[mesh_id] = bucket
        end
        fac._pool_seq = (fac._pool_seq or 0) + 1
        bucket[#bucket + 1] = {
          unit = u, pos = pos, scale = scale, mesh_id = mesh_id, seq = fac._pool_seq, rot_dirty = false,
          released_frame = -1,
        }
        fac._pool_size = (fac._pool_size or 0) + 1
      end
      created = created + 1
      local now = read_world_time_s(world)
      if now == nil or (now - t0) >= PREWARM_BUDGET_S then break end
    end
  end
  fac._prewarm_idx = idx
  if idx > #PREWARM_MESHES then fac._prewarm_done = true end
end

local function advance_visual_clock(fac, dt)
  fac._frame = (fac._frame or 0) + 1
  if not is_finite(dt) or dt <= 0 then return end
  fac._anim_time_s = (fac._anim_time_s or 0) + dt
end

local function step_visual_animations(fac, dt)
  if is_finite(dt) and dt > 0 then
    fac._anim_time_s = (fac._anim_time_s or 0) + dt
  end
  local t = fac._anim_time_s or 0
  local list = fac._animated_handles
  if list == nil then return end
  for i = 1, #list do
    local h = list[i]
    if h ~= nil then pcall(h._apply_pickup_pose, h, t) end
  end
end

local function compute_initial_scale(desc, us)
  local cal = PickupPose.resolve_calibration(desc.kind, desc.appearance_key)
  if cal ~= nil and (desc.mesh_id == nil or desc.mesh_id == cal.mesh_id) then
    local sc = cal.scale * us
    return sc, sc, sc
  end
  local specs = ArenaViewApi.Config.MESH_SPECS
  local spec = (specs ~= nil and desc.mesh_id ~= nil) and specs[desc.mesh_id] or DEFAULT_MESH_SPEC
  local sz_t = spec.size
  local bx, by, bz = pos1(sz_t and sz_t.x), pos1(sz_t and sz_t.y), pos1(sz_t and sz_t.z)
  if desc.shape == "trail" or desc.shape == "line" then
    local wm = desc.width_m or desc.diameter_m or 0.45
    return wm * us / bx, 0.35 * us / by, wm * us / bz
  end
  local sxm = desc.scale_x_m or desc.diameter_m or 1
  local sym, szm = desc.scale_y_m or desc.diameter_m or sxm, desc.scale_z_m or desc.diameter_m or sxm
  if spec.pivot == "bottom" then
    local uni = math.max(sxm, sym, szm) * us / math.max(bx, by, bz)
    return uni, uni, uni
  end
  local thick = (desc.shape == "ring" and sym >= sxm * 0.5) and (sxm * 0.18) or sym
  return sxm * us / bx, thick * us / by, szm * us / bz
end

local function create_render_handle(fac, desc)
  local h = setmetatable({
    _factory = fac, _units = {}, _positions = {}, _scales = {}, _last_transforms = {}, _unit_meshes = {},
    _unit_rot_dirty = {},
  }, WorldRenderHandle)
  local count = desc.shape == "trail" and 5
    or (desc.shape == "line" and math.max(2, math.min(8, math.ceil(desc.length_m or 0))) or 1)
  local want_mesh = desc.mesh_id or desc.fallback_mesh_id
  -- SE sdk 10.0.404 实测约束：CreateUnit 构造期传入 Scale=(1,1,1) 再同帧 SetRenderMeshWithDefaultSkin + 改 Scale
  -- 会导致渲染侧停留在构造期 Scale；须在 CreateUnit 时直接写入目标初始 Scale，同 mesh 池化复用则跳过换肤。
  local isx, isy, isz = compute_initial_scale(desc, fac._meters_to_units)
  for _ = 1, count do
    local pooled = acquire_pooled_unit(fac, want_mesh)
    if pooled ~= nil then
      local idx = #h._units + 1
      local u = pooled.unit
      h._units[idx], h._positions[idx], h._scales[idx] = u, pooled.pos, pooled.scale
      h._last_transforms[idx], h._unit_meshes[idx] = {}, pooled.mesh_id
      h._unit_rot_dirty[idx] = pooled.rot_dirty == true
      if idx == 1 and type(u.PivotTo) == "function" then h._pivot_to = u.PivotTo end
    else
      local pos, scale = new_vec3(0, 0, 0), new_vec3(isx, isy, isz)
      -- 禁用静态优化（eggy-se-perf）：客户端动态渲染实体需实时移动与旋转。
      local ok, u = pcall(fac._world.CreateUnit, fac._world, "RenderUnit", {
        Position = pos, Scale = scale, ModelVisible = false, ModelAlpha = 1,
        UseSkinList = false, CastShadow = false, IsStaticOptimization = false, Parent = fac._parent,
      })
      if ok and u ~= nil then
        fac._create_unit_count = (fac._create_unit_count or 0) + 1
        fac._pool_misses = (fac._pool_misses or 0) + 1
        local idx = #h._units + 1
        h._units[idx], h._positions[idx], h._scales[idx], h._last_transforms[idx] = u, pos, scale, {}
        h._unit_rot_dirty[idx] = false
        if idx == 1 and type(u.PivotTo) == "function" then h._pivot_to = u.PivotTo end
      end
    end
  end
  if #h._units == 0 or not pcall(h.update, h, desc, true) then
    destroy_handle_raw(h)
    return nil
  end
  for i = 1, #h._units do pcall(write_raw, h._units[i], "ModelVisible", nil, true) end
  if h._halo_unit ~= nil then pcall(write_raw, h._halo_unit, "ModelVisible", nil, true) end
  fac._successful_creates = (fac._successful_creates or 0) + 1
  return h
end

local function apply_camera_props(cam_unit, mode, pitch, dist, focus, pos, cf)
  if mode ~= nil then cam_unit.Mode = mode end
  cam_unit.Pitch, cam_unit.Distance, cam_unit.Focus, cam_unit.Position, cam_unit.CFrame = pitch, dist, focus, pos, cf
end

local function sync_camera(s)
  if s.arena_view == nil or Vector3 == nil or type(Vector3.New) ~= "function" then return false end
  local cam_unit = resolve_world(true)
  local cam = cam_unit ~= nil and s.arena_view:view().camera or nil
  if cam == nil or (not cam.has_target and not s.death_hold_active) then return false end
  local fx, fz, pitch = (cam.x_m or 0) * M2U, (cam.y_m or 0) * M2U, cam.pitch_deg or 55
  if s.feedback_runtime ~= nil then
    local sx, sz = s.feedback_runtime:camera_shake_offset()
    fx, fz = fx + sx, fz + sz
  end
  local dist, rad = (cam.distance_m or 0) * M2U, pitch * math.pi / 180
  local px, py, pz, vecs = fx, dist * math.sin(rad), fz + dist * math.cos(rad), s.camera_vectors
  if vecs == nil then
    vecs = { focus = new_vec3(0, 0, 0), position = new_vec3(0, 0, 0),
      direction = new_vec3(0, 0, 0), up = new_vec3(0, 1, 0) }
    s.camera_vectors = vecs
  end
  local focus, pos, dir = vecs.focus, vecs.position, vecs.direction
  if focus == nil or pos == nil or dir == nil
    or vecs.lfx ~= fx or vecs.lfz ~= fz or vecs.lpy ~= py or vecs.lpz ~= pz then
    -- Issue #47 只读回退：相机值未变化时复用上次构造的只读向量，避免静止帧重复分配。
    focus, pos, dir = write_vec3(focus, fx, 0, fz), write_vec3(pos, px, py, pz), write_vec3(dir, fx - px, -py, fz - pz)
    if focus == nil or pos == nil or dir == nil then return false end
    vecs.focus, vecs.position, vecs.direction, vecs.lfx, vecs.lfz, vecs.lpy, vecs.lpz = focus, pos, dir, fx, fz, py, pz
  end
  local cf = pos
  if CFrame ~= nil and type(CFrame.LookAlong) == "function" then
    -- CFrame.LookAlong 只返回新对象且 API 未提供就地覆写，构造结果无法复用。
    local ok, built = pcall(CFrame.LookAlong, pos, dir, vecs.up)
    if ok and built ~= nil then cf = built end
  end
  pcall(apply_camera_props, cam_unit, Enums and Enums.CameraMode and Enums.CameraMode.SCRIPTABLE,
    pitch, dist, focus, pos, cf)
  return true
end

---@class ClientMoveInput
---@field uis table           -- UserInputService 引用
---@field active boolean      -- 是否已发送非零方向、需要在归零/切出 HUD/release_capture/dispose 时归零
---@field joy_active boolean  -- 原生摇杆当前是否处于非零活跃态
---@field joy_x number        -- 原生摇杆最近一次有效世界方向 X
---@field joy_z number        -- 原生摇杆最近一次有效世界方向 Z
---@field key_w boolean
---@field key_a boolean
---@field key_s boolean
---@field key_d boolean
---@field visible boolean?    -- 当前期望投影到 CoreGuiType.Joystick 的显隐状态
---@field synced boolean      -- StarterGui:SetCoreGuiEnabled(Joystick, visible) 是否已成功同步
---@field right_active boolean? -- 镜像右摇杆是否已完整激活并接管
---@field native_off boolean? -- 镜像激活成功后原生摇杆是否已确认关闭
---@field buf_active boolean  -- UI 切态窗口内是否缓冲了未送出的摇杆方向
---@field buf_x number        -- 切态缓冲世界方向 X
---@field buf_z number        -- 切态缓冲世界方向 Z
---@field buf_expires_s number -- 切态缓冲截止时钟（秒）

---@class ClientSkillInput
---@field last_cast_frame integer? -- 最近一次释放技能对应的更新帧序号（同帧防重）
---@field buf_active boolean?      -- 150ms 条件技能预缓冲是否活跃
---@field buf_expires_s number?    -- 技能预缓冲过期时钟（秒）

local function set_core_gui_enabled(gui_key, enabled)
  local sg, cgt = get_service("StarterGui"), Enums and Enums.CoreGuiType
  local gui_type = cgt ~= nil and cgt[gui_key] or nil
  if sg == nil or type(sg.SetCoreGuiEnabled) ~= "function" or gui_type == nil then
    return true
  end
  local ok = pcall(sg.SetCoreGuiEnabled, sg, gui_type, enabled == true)
  return ok == true
end

-- 永久禁用的原生 CoreGui 控件以位掩码记录待同步项；每帧仅在仍有未成功项时重试，失败不静默丢失。
local function sync_disabled_core_gui(s)
  local mask = s.disabled_core_gui_mask
  if mask == 0 then return true end
  local sg, cgt = get_service("StarterGui"), Enums and Enums.CoreGuiType
  if sg == nil or type(sg.SetCoreGuiEnabled) ~= "function" or cgt == nil then return false end
  for i = 1, #DISABLED_CORE_GUI do
    local bit = 1 << (i - 1)
    if (mask & bit) ~= 0 then
      local gui_type = cgt[DISABLED_CORE_GUI[i]]
      local ok = gui_type == nil or pcall(sg.SetCoreGuiEnabled, sg, gui_type, false)
      if ok then mask = mask & ~bit end
    end
  end
  s.disabled_core_gui_mask = mask
  return mask == 0
end

local function clear_move_input(s)
  local mi = s.move_input
  if mi == nil then return end
  mi.joy_active, mi.joy_x, mi.joy_z = false, 0, 0
  mi.key_w, mi.key_a, mi.key_s, mi.key_d = false, false, false, false
  mi.buf_active, mi.buf_x, mi.buf_z, mi.buf_expires_s = false, 0, 0, 0
  if not mi.active then return end
  mi.active = false
  if s.input ~= nil then s.input:set_direction(0, 0) end
end

local function read_cam_basis(cam)
  local cf = cam ~= nil and cam.CFrame or nil
  local r, l = cf and cf.RightVector, cf and cf.LookVector
  if r == nil or l == nil or not is_finite(r.x) or not is_finite(r.z) or not is_finite(l.x) or not is_finite(l.z) then
    return nil
  end
  local rl, ll = math.sqrt(r.x * r.x + r.z * r.z), math.sqrt(l.x * l.x + l.z * l.z)
  if rl < 1e-6 or ll < 1e-6 then return nil end
  return r.x / rl, r.z / rl, l.x / ll, l.z / ll
end

local function map_screen_direction(dx, dy, length, cam)
  if not is_finite(dx) or not is_finite(dy) or (length ~= nil and not is_finite(length)) then
    return nil, nil
  end
  if length ~= nil and length <= 0 then return 0, 0 end
  local d2 = dx * dx + dy * dy
  if d2 < Input.DIRECTION_DEADZONE * Input.DIRECTION_DEADZONE then return 0, 0 end
  if d2 > 1 then
    local d = math.sqrt(d2)
    dx, dy = dx / d, dy / d
  end
  -- ADR-0004：默认相机位于蛇头 +Z 上方看向 -Z，RightVector 指向世界 -X；屏幕上为 +y、右为 +x。
  ---@type boolean, unknown, unknown, unknown, unknown
  local ok, rx, rz, lx, lz = pcall(read_cam_basis, cam)
  if ok and type(rx) == "number" and type(rz) == "number" and type(lx) == "number" and type(lz) == "number" then
    return rx * dx + lx * dy, rz * dx + lz * dy
  end
  return -dx, -dy
end

local function read_input_key(input_obj)
  return input_obj.UserInputType, input_obj.KeyCode
end

---@return "key_w"|"key_a"|"key_s"|"key_d"|nil
local function resolve_wasd_field(input_obj)
  if input_obj == nil then return nil end
  ---@type boolean, unknown, unknown
  local ok, input_type, key_code = pcall(read_input_key, input_obj)
  if not ok or key_code == nil then return nil end
  local enums = Enums
  local uit = enums and enums.UserInputType
  local kb = uit and uit.Keyboard
  if kb ~= nil and input_type ~= nil and input_type ~= kb then return nil end
  local kc = enums and enums.KeyCode
  if kc == nil then return nil end
  if key_code == kc.W then return "key_w" end
  if key_code == kc.A then return "key_a" end
  if key_code == kc.S then return "key_s" end
  if key_code == kc.D then return "key_d" end
  return nil
end

---@return boolean
local function is_keyboard_input(input_obj, key)
  if input_obj == nil then return false end
  ---@type boolean, unknown, unknown
  local ok, input_type, key_code = pcall(read_input_key, input_obj)
  if not ok or key_code == nil then return false end
  local enums = Enums
  local uit = enums and enums.UserInputType
  local kb = uit and uit.Keyboard
  if kb == nil or input_type ~= kb then return false end
  local kc = enums and enums.KeyCode
  return kc ~= nil and key_code == kc[key]
end

local function sync_move_direction(s)
  local mi = s.move_input
  if active_session ~= s or s.input == nil or mi == nil
    or s.active_ui_mode ~= M_HUD or s.release_capture then
    return
  end
  local wx, wz = 0, 0
  if mi.joy_active then
    wx, wz = mi.joy_x, mi.joy_z
  else
    local dx = (mi.key_d and 1 or 0) - (mi.key_a and 1 or 0)
    local dy = (mi.key_w and 1 or 0) - (mi.key_s and 1 or 0)
    if dx ~= 0 or dy ~= 0 then
      local mx, mz = map_screen_direction(dx, dy, nil, resolve_world(true))
      if mx ~= nil and mz ~= nil then wx, wz = mx, mz end
    end
  end
  if wx ~= 0 or wz ~= 0 then
    mi.active = true
    s.last_input_sample_s = s.clock_s
    if s.arena_view ~= nil then s.arena_view:set_local_desired_direction(wx, wz) end
    s.input:set_direction(wx, wz)
  elseif mi.active then
    mi.active = false
    s.last_input_sample_s = s.clock_s
    if s.arena_view ~= nil then s.arena_view:set_local_desired_direction(0, 0) end
    s.input:set_direction(0, 0)
  end
end

local function query_key_down(uis, key_code)
  local fn = uis.IsKeyDown
  if type(fn) ~= "function" then return nil end
  return fn(uis, key_code)
end

---@return boolean?
local function is_key_down(uis, key_code)
  if uis == nil or key_code == nil then return nil end
  ---@type boolean, unknown
  local ok, down = pcall(query_key_down, uis, key_code)
  if not ok or type(down) ~= "boolean" then return nil end
  return down
end

local function reconcile_keyboard_keys(s)
  local mi = s.move_input
  if mi == nil or not (mi.key_w or mi.key_a or mi.key_s or mi.key_d) then return end
  local kc = Enums and Enums.KeyCode
  if kc == nil then return end
  local uis, changed = mi.uis, false
  if mi.key_w and is_key_down(uis, kc.W) == false then mi.key_w, changed = false, true end
  if mi.key_a and is_key_down(uis, kc.A) == false then mi.key_a, changed = false, true end
  if mi.key_s and is_key_down(uis, kc.S) == false then mi.key_s, changed = false, true end
  if mi.key_d and is_key_down(uis, kc.D) == false then mi.key_d, changed = false, true end
  if changed and not mi.joy_active then sync_move_direction(s) end
end

local function read_joystick_snapshot(uis)
  if uis == nil then return nil, nil, nil end
  local get_vec, get_len = uis.GetJoystickMoveVector, uis.GetJoystickMoveLength
  if type(get_vec) ~= "function" then return nil, nil, nil end
  local ok_v, vec = pcall(get_vec, uis)
  if not ok_v or vec == nil then return nil, nil, nil end
  local len = nil
  if type(get_len) == "function" then
    local ok_l, raw_len = pcall(get_len, uis)
    if ok_l and is_finite(raw_len) then len = raw_len end
  end
  local vx, vy = vec.x, vec.y
  if not is_finite(vx) or not is_finite(vy) then return nil, nil, nil end
  return vx, vy, len
end

local function sync_joystick_and_buffer_on_hud_enter(s)
  local mi = s.move_input
  if mi == nil or s.mirrored or s.active_ui_mode ~= M_HUD or s.release_capture or mi.visible ~= true then return end
  local vx, vy, len = read_joystick_snapshot(mi.uis)
  if vx ~= nil and vy ~= nil then
    local wx, wz = map_screen_direction(vx, vy, len, resolve_world(true))
    if wx ~= nil and (wx ~= 0 or wz ~= 0) then
      mi.joy_active, mi.joy_x, mi.joy_z = true, wx, wz
      mi.buf_active = false
      sync_move_direction(s)
      return
    end
  end
  if mi.buf_active and s.clock_s <= mi.buf_expires_s and (mi.buf_x ~= 0 or mi.buf_z ~= 0) then
    mi.joy_active, mi.joy_x, mi.joy_z = true, mi.buf_x, mi.buf_z
    mi.buf_active = false
    sync_move_direction(s)
  else
    mi.buf_active = false
  end
end

local function sync_keyboard_keys_on_hud_enter(s)
  local mi = s.move_input
  if mi == nil or mi.uis == nil then return end
  local kc = Enums and Enums.KeyCode
  if kc == nil then return end
  local uis = mi.uis
  local w = is_key_down(uis, kc.W)
  local a = is_key_down(uis, kc.A)
  local sv = is_key_down(uis, kc.S)
  local d = is_key_down(uis, kc.D)
  if w == nil and a == nil and sv == nil and d == nil then return end
  mi.key_w, mi.key_a, mi.key_s, mi.key_d = w == true, a == true, sv == true, d == true
  if (mi.key_w or mi.key_a or mi.key_s or mi.key_d) and not mi.joy_active then sync_move_direction(s) end
end

local function project_joystick(s, vis)
  if not vis then clear_move_input(s) end
  local mi = s.move_input
  if mi == nil then return end
  local function fallback_right_hand()
    local rj = s.right_joystick
    if rj ~= nil then
      pcall(rj.set_disabled, rj, true)
      pcall(rj.set_enabled, rj, false)
      pcall(rj.set_visible, rj, false)
    end
    if type(s.set_right_hand_preference) == "function" then
      s.set_right_hand_preference()
    else
      if s.mirrored then
        mi.buf_active = false
        mi.joy_active, mi.joy_x, mi.joy_z = false, 0, 0
        sync_move_direction(s)
      end
      s.mirrored = false
    end
    mi.right_active, mi.native_off = false, false
    mi.visible, mi.synced = nil, false
  end
  local mirrored = vis and s.mirrored == true
  if mirrored and s.right_joystick == nil then
    fallback_right_hand()
    mirrored = false
  end
  if mirrored then
    local rj = s.right_joystick
    local activated = mi.right_active == true
    if not activated then
      -- 先完整激活右摇杆（Enabled/TouchEnabled/Visible 全部写成功），再允许关闭原生摇杆。
      local enabled = rj:set_enabled(true) == true
      local touch = rj:set_disabled(false) == true
      local shown = rj:set_visible(true) == true
      activated = enabled and touch and shown
      if not activated then
        fallback_right_hand()
        mirrored = false
      end
    end
    if mirrored then
      local native_off = mi.native_off == true
      if not native_off then
        native_off = set_core_gui_enabled("Joystick", false) == true
        mi.native_off = native_off
      end
      if not native_off then
        fallback_right_hand()
        mirrored = false
      end
    end
    if mirrored then
      mi.visible, mi.synced, mi.right_active = false, true, true
      return
    end
  end
  local rj = s.right_joystick
  if rj ~= nil and (mi.right_active or not vis) then
    pcall(rj.set_disabled, rj, true)
    pcall(rj.set_enabled, rj, false)
    pcall(rj.set_visible, rj, false)
  end
  mi.right_active, mi.native_off = false, false
  local native = vis and not s.mirrored
  if mi.visible ~= native then mi.visible, mi.synced = native, false end
  if not mi.synced then mi.synced = set_core_gui_enabled("Joystick", native) end
end

local function hide_combat_banner(s)
  local cb = s.combat_banner
  if cb == nil or not cb.visible then return end
  cb.visible = false
  cb.bg:set_visible(false)
  cb.label:set_visible(false)
end

local function show_combat_banner(s, text, bg_rgba, expires_s)
  local cb = s.combat_banner
  if cb == nil or type(text) ~= "string" or text == "" then return end
  cb.visible = true
  cb.expires_s = expires_s
  cb.bg:set_rgba(bg_rgba)
  cb.label:set_text(text)
  cb.bg:set_visible(true)
  cb.label:set_visible(true)
end

local function skip_death_hold(s)
  if not s.death_hold_active then return end
  s.death_hold_active = false
  s.death_hold_until_s = 0
  hide_combat_banner(s)
  mark_sync(s)
end

local function apply_ui_feedback_cue(s, cue)
  local ct = cue.cue_type
  if ct == "hud_pulse" then
    if s.hud_panel ~= nil then s.hud_panel:pulse_stat(cue.pulse_target) end
  elseif ct == "kill_banner" then
    local idx = cue.kill_streak or 1
    if idx < 1 then idx = 1 elseif idx > #KILL_STREAK_TEXT then idx = #KILL_STREAK_TEXT end
    show_combat_banner(s, KILL_STREAK_TEXT[idx], BANNER_KILL_BG, s.clock_s + BANNER_KILL_DURATION_S)
  elseif ct == "death_hold" then
    if s.auto_mount_enabled and not s.revive_waiting then
      s.death_hold_active = true
      if s.skill_input ~= nil then s.skill_input.buf_active = false end
      if s.hud_panel ~= nil then s.hud_panel:cancel_cast() end
      s.death_hold_started_s = s.clock_s
      s.death_hold_until_s = s.clock_s + (cue.hold_s or ArenaView.DEATH_HOLD_NORMAL_S)
      local cause_txt = cue.cause ~= nil and DEATH_CAUSE_TEXT[cue.cause] or nil
      if cause_txt ~= nil then show_combat_banner(s, cause_txt, BANNER_DEATH_BG, s.death_hold_until_s) end
      mark_sync(s)
    end
  end
end

local function drain_and_apply_feedback(s)
  local av = s.arena_view
  if av == nil then return end
  local cues, n = av:drain_feedback_cues()
  if n <= 0 then return end
  if s.feedback_runtime ~= nil then
    s.feedback_runtime:consume_cues(cues, n, s._ui_cue_handler)
  else
    for i = 1, n do
      local c = cues[i]
      if c ~= nil then
        local ct = c.cue_type
        if ct == "hud_pulse" or ct == "kill_banner" or ct == "death_hold" then
          apply_ui_feedback_cue(s, c)
        end
      end
    end
  end
end

local function has_nearby_skill_pickup(view)
  if view == nil or view.local_entity_id == nil then return false end
  local snakes, pickups = view.snakes, view.pickups
  if snakes == nil or pickups == nil or #pickups == 0 then return false end
  local lx, ly = nil, nil
  for i = 1, #snakes do
    if snakes[i].entity_id == view.local_entity_id then
      lx, ly = snakes[i].x_m, snakes[i].y_m
      break
    end
  end
  if lx == nil or ly == nil then return false end
  local skill_cfg = Kernel.Config.SKILLS
  for i = 1, #pickups do
    local p = pickups[i]
    if p ~= nil and skill_cfg[p.pickup_kind] ~= nil then
      local dx, dy = p.x_m - lx, p.y_m - ly
      if dx * dx + dy * dy <= SKILL_NEAR_PICKUP_SQ then return true end
    end
  end
  return false
end

local function try_cast_held_skill(s, si)
  if si == nil or si.last_cast_frame == s.update_frame or s.active_ui_mode ~= M_HUD
    or s.release_capture or s.death_hold_active or not s.in_arena or s.revive_waiting then return false end
  local skill = s.held_skill
  if skill == nil or s.input == nil then return false end
  local ok, err = s.input:cast_skill(skill)
  if ok then
    si.buf_active = false
    si.last_cast_frame = s.update_frame
    if s.arena_view ~= nil then
      s.arena_view:trigger_local_skill_anticipation(skill)
      drain_and_apply_feedback(s)
    end
    return true
  end
  if err == Protocol.VERDICTS.RATE_LIMITED and not si.buf_active then
    si.buf_active = true
    si.buf_expires_s = s.clock_s + SKILL_BUFFER_WINDOW_S
  end
  return false
end

local function flush_skill_buffer(s)
  local si = s.skill_input
  if si == nil or not si.buf_active then return end
  if s.clock_s > (si.buf_expires_s or 0) then
    si.buf_active = false
    return
  end
  if active_session ~= s or s.input == nil or s.active_ui_mode ~= M_HUD or s.release_capture then return end
  if s.held_skill == nil then return end
  if si.last_cast_frame == s.update_frame then return end
  if s.hud_panel ~= nil then s.hud_panel:cast_skill() end
end

local function trigger_skill_cast(s, si)
  if active_session ~= s or s.input == nil or s.skill_input ~= si then return end
  if s.death_hold_active then
    skip_death_hold(s)
    return
  end
  if si.last_cast_frame == s.update_frame then return end
  if s.active_ui_mode == M_HUD and not s.release_capture and s.held_skill ~= nil then
    if s.hud_panel ~= nil then s.hud_panel:cast_skill() end
    return
  end
  -- 150ms 条件技能预缓冲：仅在 HUD 切态过渡或 4m 内有地面技能拾取物时激活，杜绝空手误触误发。
  if s.in_arena and s.panel_intent == nil and not s.revive_waiting and not s.release_capture then
    local transitioning = s.active_ui_mode ~= M_HUD
    if transitioning or (s.arena_view ~= nil and has_nearby_skill_pickup(s.arena_view:view())) then
      si.buf_active = true
      si.buf_expires_s = s.clock_s + SKILL_BUFFER_WINDOW_S
    end
  end
end

local function write_panel_states(s, view)
  if s.color_panel ~= nil then s.color_panel:Update(view) end
  local prev_waiting = s.revive_waiting
  local waiting = view.local_player ~= nil and view.local_player.revive ~= nil
  local shop_closed = false
  if s.revive_panel ~= nil then
    local shopping = s.revive_panel:view().shop_source == "color"
    local revive = s.revive_panel:Update(view)
    shop_closed = shopping and revive.shop_source ~= "color"
    waiting = revive.visible and revive.shop_source ~= "color"
  end
  if waiting and not prev_waiting and s.death_hold_active and view.local_player ~= nil and view.local_player.revive ~= nil then
    local hold_s = ArenaView.resolve_death_hold_s(view.local_player.revive.total_ticks)
    local cap_until = (s.death_hold_started_s or s.clock_s) + hold_s
    if cap_until < (s.death_hold_until_s or cap_until) then s.death_hold_until_s = cap_until end
  end
  local snake, eid = nil, view.local_entity_id
  if eid ~= nil then
    for i = 1, #view.snakes do
      local sn = view.snakes[i]
      if sn.entity_id == eid and sn.kind == Protocol.ENTITY_KINDS.PLAYER then
        snake = sn
        break
      end
    end
  end
  local in_arena, confirmed, intent = snake ~= nil, s.color_confirmed or (snake ~= nil), s.panel_intent
  if snake and not s.color_confirmed and s.local_account_id then
    last_color_by_account[s.local_account_id] = snake.color_index
  end
  if in_arena and s.death_hold_active then
    s.death_hold_active = false
    hide_combat_banner(s)
  end
  if waiting or not in_arena then intent = nil end
  if waiting or in_arena ~= s.in_arena then s.board_open = false end
  local release = s.release_capture
    or ((waiting or not in_arena) and s.move_input ~= nil and s.move_input.active)
  local skill = snake and snake.held_skill or nil
  local cast_seq = snake and snake.skill_cast_seq or 0
  local changed = shop_closed or in_arena ~= s.in_arena or confirmed ~= s.color_confirmed or waiting ~= s.revive_waiting
    or intent ~= s.panel_intent or release ~= s.release_capture or skill ~= s.held_skill or cast_seq ~= s.skill_cast_seq
  s.in_arena, s.color_confirmed, s.revive_waiting = in_arena, confirmed, waiting
  s.panel_intent, s.release_capture, s.held_skill, s.skill_cast_seq = intent, release, skill, cast_seq
  if s.hud_panel ~= nil then s.hud_panel:Update(view) end
  if s.gm_panel ~= nil then s.gm_panel:Update(view) end
  if changed then mark_sync(s) end
  if skill ~= nil then flush_skill_buffer(s) end
end

local PANEL_SPECS = {
  { "leaderboard_panel", M_LB }, { "revive_panel", M_REVIVE },
  { "gm_panel", M_GM }, { "color_panel", M_COLOR }, { "hud_panel", M_HUD },
}
local ENTER_PANEL = { [M_LB] = "leaderboard_panel", [M_REVIVE] = "revive_panel", [M_COLOR] = "color_panel" }

local function sync_panel_mode(s, mode, full)
  if active_session ~= s then return end
  local prev_mode = s.active_ui_mode
  local overlay = mode == M_HUD and s.board_open
  if full then
    if s.release_capture then
      clear_move_input(s)
      s.release_capture = false
      if active_session ~= s then return end
    end
    s.project_modal = true
    if s.active_ui_mode ~= mode then s.active_ui_mode = nil end
    local hud = s.active_ui_mode == M_HUD
    for i = 1, #PANEL_SPECS do
      local sp, p = PANEL_SPECS[i], s[PANEL_SPECS[i][1]]
      if mode ~= sp[2] and p ~= nil and not (overlay and sp[2] == M_LB) then
        if sp[2] == M_GM then
          p:set_mode(hud, false)
        else
          p:set_visible(false)
        end
      end
    end
    if mode ~= M_HUD then
      if s.skill_input ~= nil then s.skill_input.buf_active = false end
      project_joystick(s, false)
    end
  end
  if active_session ~= s or not s.project_modal then return end
  local hud_active = mode == M_HUD and s.active_ui_mode == M_HUD
  for i = 1, #PANEL_SPECS do
    local sp, p = PANEL_SPECS[i], s[PANEL_SPECS[i][1]]
    if mode ~= sp[2] and not (sp[2] == M_GM and hud_active) and not (overlay and sp[2] == M_LB)
      and p ~= nil and not p:_projection_hidden() then return end
  end
  if mode ~= M_HUD and s.move_input ~= nil and not s.move_input.synced then
    return
  end
  s.project_modal = false
  if mode == M_HUD then
    if s.hud_panel ~= nil then s.hud_panel:set_visible(true) end
    if s.gm_panel ~= nil then s.gm_panel:set_mode(not overlay, false) end
    if overlay and s.leaderboard_panel then
      s.leaderboard_panel:set_battle(true)
      s.leaderboard_panel:set_visible(true)
    end
    project_joystick(s, true)
  elseif mode == M_GM then
    if s.gm_panel ~= nil then s.gm_panel:set_mode(false, true) end
  else
    local ep = mode and ENTER_PANEL[mode] and s[ENTER_PANEL[mode]] or nil
    if mode == M_LB and ep then ep:set_battle(false) end
    if ep ~= nil then ep:set_visible(true) end
  end
  local tog = s.leaderboard_toggle
  if tog ~= nil then
    local show = not overlay and (mode == M_HUD or mode == M_COLOR or mode == M_GM)
    tog:set_visible(show)
    tog:set_disabled(not show)
  end
  s.active_ui_mode = mode
  if mode == M_HUD and prev_mode ~= M_HUD then
    sync_joystick_and_buffer_on_hud_enter(s)
    sync_keyboard_keys_on_hud_enter(s)
  end
end

local function close_leaderboard(s)
  if active_session ~= s or not s.board_open then return end
  s.board_open = false
  mark_sync(s)
  flush_control(s)
end

local function refresh_resolution(s)
  local w, h = read_device_resolution()
  if w ~= nil and h ~= nil and (w ~= s.screen_w or h ~= s.screen_h) then
    s.screen_w, s.screen_h, s.relayout_dirty = w, h, true
    s.sync_rev:set(s.sync_rev:now() + 1)
  end
end

local function steer(s, mi, wx, wz)
  mi.buf_active = false
  mi.joy_active, mi.joy_x, mi.joy_z = wx ~= 0 or wz ~= 0, wx, wz
  sync_move_direction(s)
end

local function mount_right_joystick(s, fac)
  local node = create_unit_node(fac, "EUIJoystick", "right_joystick", nil, T.Z.HUD_ACCENT, {
    Enabled = true, TouchEnabled = false, SwallowTouchEnabled = true,
  })
  if not node then return nil end
  local connection = fac:connect(node._node.OnValueChanged, function(angle, distance)
    local mi = s.move_input
    if active_session ~= s or not s.mirrored or not mi or not mi.synced or s.active_ui_mode ~= M_HUD
      or s.release_capture or not is_finite(angle) or not is_finite(distance) then return end
    local radians = math.rad(angle)
    local wx, wz = map_screen_direction(distance * math.sin(radians), distance * math.cos(radians),
      distance, resolve_world(true))
    if wx ~= nil then steer(s, mi, wx, wz) end
  end)
  if connection then fac.right_joystick = node end
end

local function mount_move_input(s, scope)
  local uis = get_service("UserInputService")
  assert(uis ~= nil, "move_input_unavailable")
  ---@type ClientMoveInput
  local mi = {
    uis = uis, active = false, joy_active = false, joy_x = 0, joy_z = 0,
    key_w = false, key_a = false, key_s = false, key_d = false, visible = false, synced = false,
    buf_active = false, buf_x = 0, buf_z = 0, buf_expires_s = 0,
  }

  local function connect_sig(sig, cb)
    local conn = assert(safe_connect(sig, cb), "move_input_unavailable")
    scope:on_cleanup(function() pcall(safe_release, conn) end)
  end

  -- SE 实机按下首帧可能派发 JoystickMove(0, 0, 0)，JoystickStart 不发零包，待越过死区后再激活。
  connect_sig(uis.JoystickStart, function() end)
  connect_sig(uis.JoystickMove, function(x, y, length)
    if active_session ~= s or s.mirrored or s.input == nil or s.move_input ~= mi then return end
    local wx, wz = map_screen_direction(x, y, length, resolve_world(true))
    if wx == nil then return end
    if s.active_ui_mode ~= M_HUD or s.release_capture or mi.visible ~= true then
      -- 选色/复活/切态过渡窗口（非主动打开榜单或 GM 弹窗）缓存最新有效摇杆方向，待进入 HUD 首帧无缝衔接。
      if s.panel_intent == nil and not s.release_capture then
        if wx == 0 and wz == 0 then
          mi.buf_active, mi.buf_x, mi.buf_z = false, 0, 0
        else
          mi.buf_active, mi.buf_x, mi.buf_z = true, wx, wz
          mi.buf_expires_s = s.clock_s + INPUT_BUFFER_WINDOW_S
        end
      end
      return
    end
    steer(s, mi, wx, wz)
  end)
  connect_sig(uis.JoystickEnd, function()
    if active_session ~= s or s.mirrored or s.move_input ~= mi then return end
    steer(s, mi, 0, 0)
  end)
  connect_sig(uis.InputBegan, function(input_obj, game_processed)
    if s.death_hold_active and active_session == s then
      skip_death_hold(s)
      return
    end
    if game_processed == true then return end
    if active_session ~= s or s.input == nil or s.move_input ~= mi
      or s.active_ui_mode ~= M_HUD or s.release_capture then
      return
    end
    local field = resolve_wasd_field(input_obj)
    if field == nil or mi[field] then return end
    mi[field] = true
    if not mi.joy_active then sync_move_direction(s) end
  end)
  connect_sig(uis.InputEnded, function(input_obj)
    if active_session ~= s or s.move_input ~= mi then return end
    local field = resolve_wasd_field(input_obj)
    if field == nil or not mi[field] then return end
    mi[field] = false
    if not mi.joy_active and s.active_ui_mode == M_HUD and not s.release_capture then sync_move_direction(s) end
  end)
  scope:on_cleanup(function()
    clear_move_input(s)
    set_core_gui_enabled("Joystick", false)
    if s.move_input == mi then s.move_input = nil end
  end)
  mi.synced = set_core_gui_enabled("Joystick", false)
  s.move_input = mi
  return mi
end

local function mount_skill_input(s, scope)
  local uis = get_service("UserInputService")
  assert(uis ~= nil, "skill_input_unavailable")
  ---@type ClientSkillInput
  local si = {}

  local function connect_sig(sig, cb)
    local conn = assert(safe_connect(sig, cb), "skill_input_unavailable")
    scope:on_cleanup(function() pcall(safe_release, conn) end)
  end

  connect_sig(uis.InputBegan, function(input_obj, game_processed)
    if game_processed == true then return end
    if s.board_open and is_keyboard_input(input_obj, "Escape") then
      close_leaderboard(s)
    elseif is_keyboard_input(input_obj, "Space") then
      trigger_skill_cast(s, si)
    end
  end)
  scope:on_cleanup(function()
    if s.skill_input == si then s.skill_input = nil end
  end)
  s.skill_input = si
  return si
end

local function set_panel_intent(s, next_intent)
  if next_intent ~= s.panel_intent then
    s.panel_intent = next_intent
    mark_sync(s)
  end
  flush_control(s)
end

local function create_leaderboard_toggle(s, fac)
  local btn = fac:create_button("btn_toggle_leaderboard", { text = "榜单", z_order = T.Z.MODAL_LABEL })
  if btn == nil then return nil end
  local cb = function()
    local m = s.active_ui_mode
    if active_session == s and s.leaderboard_panel and not s.board_open and not s.death_hold_active
      and (m == M_HUD or m == M_COLOR or m == M_GM) then
      s.board_open, s.panel_intent = true, nil
      mark_sync(s)
      flush_control(s)
      if active_session == s and s.input then s.input:request_leaderboards() end
    end
  end
  return btn:on_click(cb) and btn or nil
end

local function subscribe_channel(s, fac, ch, handler)
  retain(fac._cleanups, safe_release,
    s.channel:on_message(function(msg) if active_session == s then handler(msg) end end, ch))
end

local function create_gm_panel(s, fac)
  ---@type ClientGmPanel
  local p
  p = UiKit.GmPanel.new(fac, {
    on_open = function(open)
      local m = s.active_ui_mode
      if active_session == s and not s.board_open and (m == M_HUD or m == M_GM) then
        set_panel_intent(s, open and M_GM or nil)
      end
    end,
    on_command = function(fields)
      if active_session ~= s or s.active_ui_mode ~= M_GM then return end
      p:set_status(Bootstrap.send_gm(fields) and ("已发送：" .. tostring(fields.action)) or "指令发送失败")
      flush_control(s)
    end,
  })
  subscribe_channel(s, fac, CH.EVENT, function(msg)
    if type(msg.events) ~= "table" then return end
    for i = 1, #msg.events do
      local ev = msg.events[i]
      if ev ~= nil and ev.event_type == Protocol.EVENT_TYPES.GM_INJECT
        and type(ev.text) == "string" and #ev.text > 0 then
        p:set_status(ev.text)
      end
    end
  end)
  return p
end

---@class ClientBootstrapRemoteEvent
---@field OnClientEvent { Connect: fun(self: table, cb: function): { Disconnect: fun(self: table) } }
---@field FireServer fun(self: ClientBootstrapRemoteEvent, payload: string)

---@class ClientBootstrapSession
---@field command_remote ClientBootstrapRemoteEvent?
---@field tree SpokeTreeInstance?
---@field channel ClientMessageChannel
---@field cleanups unknown[]
---@field sync_rev SpokeState
---@field arena_view ClientArenaView?
---@field visual_factory ClientWorldRenderFactory?
---@field input ClientInput?
---@field local_account_id string?
---@field gm_remote ClientBootstrapRemoteEvent?
---@field gm_seq integer
---@field gm_enabled boolean
---@field control_error string?
---@field init_error string?
---@field project_modal boolean?
---@field revive_sending boolean?
---@field move_input ClientMoveInput?
---@field skill_input ClientSkillInput?
---@field update_frame integer
---@field pending_controls table<table, integer>
---@field disabled_core_gui_mask integer
---@field control_pass integer
---@field clock_s number
---@field last_input_sample_s number?
---@field last_input_send_s number?
---@field last_input_throttle_ms number
---@field last_input_seq integer
---@field last_snap_recv_s number?
---@field last_snap_interval_ms number
---@field snap_recv_count integer
---@field last_spawn_req_s number?
---@field last_spawn_first_snap_ms number?
---@field last_spawn_first_move_ms number?
---@field spawn_create_unit_base integer
---@field spawn_create_unit_count integer
---@field spawn_track_active boolean
---@field spawn_has_pos boolean
---@field spawn_prev_x number
---@field spawn_prev_y number
---@field feedback_runtime ClientFeedbackRuntime?
---@field set_right_hand_preference fun()?

local SERVER_CHANNELS = { CH.EVENT, CH.LEADERBOARD, CH.REVIVE, CH.SHOP, CH.SNAPSHOT }
local channel = Channel.new()
---@type ClientArenaView?
local pending_render_dispose = nil
local pending_render_dispose_error = nil
---@type fun(builder: ClientPanelScope, s: ClientBootstrapSession, store: table?)
local install_auto_mount

local function dispose_arena_view(av)
  local ok, done, err = pcall(av.dispose, av)
  if ok and done then
    pending_render_dispose, pending_render_dispose_error = nil, nil
    return true
  end
  pending_render_dispose = av
  local why = ok and ((type(err) == "string" and #err > 0) and err
    or (type(done) == "string" and #done > 0) and done or "render_dispose_failed") or tostring(done)
  pending_render_dispose_error = why
  return false, why
end

local function flush_ui(session)
  local tree = session.tree
  if tree ~= nil and tree:has_pending() then tree:flush() end
end

local function drive_control(session)
  session.control_pass = session.control_pass + 1
  if active_session == session then
    local av = session.arena_view
    local ch = session.channel
    local pending_n = ch._tail - ch._head + 1
    if av ~= nil and pending_n > 1 then
      -- 队列积压多条网络消息（如停顿后追帧）时合并中间态 3D 渲染同步，仅在批次末尾同步一次，避免 N× 雪崩。
      session._batch_defer_render = true
      session._batch_render_dirty = false
      ch:drain(assert(session.consume))
      session._batch_defer_render = false
      if session._batch_render_dirty and active_session == session then
        session._batch_render_dirty = false
        av:advance(0)
      end
    else
      ch:drain(assert(session.consume))
    end
    if session.move_input ~= nil and not session.move_input.synced then mark_sync(session) end
    for i = 1, #PANEL_SPECS do
      local p = session[PANEL_SPECS[i][1]]
      if p ~= nil then p:_request_projection_retry() end
    end
    if session.disabled_core_gui_mask ~= 0 then sync_disabled_core_gui(session) end
  end
  flush_ui(session)
  -- 先投影新状态，再补写上次失败的独立按钮。面板自身由 PanelBase 重试。
  for slot, pass in pairs(session.pending_controls) do
    if pass < session.control_pass and active_session == session then apply_field(slot) end
  end
end

flush_control = function(s)
  local tree = s.tree
  if tree == nil or s.in_frame or s.flushing or s.revive_sending then return end
  s.flushing = true
  local ok, err = pcall(drive_control, s)
  s.flushing = false
  if not ok or tree.fault ~= nil then s.control_error = tostring(tree.fault or err) end
end

local function sync_view(s, av)
  local v = av:view()
  if s.waiting_for_room and v.local_player ~= nil then s.waiting_for_room = false end
  Spoke.batch(write_panel_states, s, v)
end

local function apply_receipt(s, msg)
  local panel = s.revive_panel
  if panel ~= nil and panel:apply_receipt(msg) and panel:view().shop_source ~= "color"
    and panel:view().visible ~= s.revive_waiting then
    s.revive_waiting = panel:view().visible
    mark_sync(s)
  end
end

local function find_local_snake_in_view(view)
  local eid, snakes = view ~= nil and view.local_entity_id or nil, view ~= nil and view.snakes or nil
  if eid == nil or snakes == nil then return nil end
  for i = 1, #snakes do
    local sn = snakes[i]
    if sn.entity_id == eid then return sn end
  end
  return nil
end

local function observe_spawn_telemetry(s, view, is_snapshot)
  if not s.spawn_track_active or s.last_spawn_req_s == nil then return end
  local local_snake = find_local_snake_in_view(view)
  if local_snake == nil then return end
  if not s.spawn_has_pos then
    if is_snapshot then
      local cur_creates = s.visual_factory ~= nil and (s.visual_factory._create_unit_count or 0) or 0
      s.last_spawn_first_snap_ms = math.max(0, (s.clock_s - s.last_spawn_req_s) * 1000)
      s.spawn_create_unit_count = math.max(0, cur_creates - s.spawn_create_unit_base)
      s.spawn_prev_x, s.spawn_prev_y, s.spawn_has_pos = local_snake.x_m, local_snake.y_m, true
    end
    return
  end
  local dx, dy = local_snake.x_m - s.spawn_prev_x, local_snake.y_m - s.spawn_prev_y
  if dx * dx + dy * dy > 1e-4 then
    s.last_spawn_first_move_ms = math.max(0, (s.clock_s - s.last_spawn_req_s) * 1000)
    s.spawn_track_active = false
  end
end

local function advance(s, dt)
  s.update_frame = s.update_frame + 1
  local valid_dt, av, inp = is_finite(dt), s.arena_view, s.input
  if s.local_account_id == nil then
    s.local_account_id = resolve_local_account_id()
    if s.local_account_id ~= nil and av ~= nil then
      av:set_local_account_id(s.local_account_id)
      sync_view(s, av)
    end
  end
  local sdt = valid_dt and math.max(0, dt) or 0
  s.clock_s = s.clock_s + sdt
  if s.poll_mount ~= nil then s.poll_mount(sdt) end
  if valid_dt and dt > 0 and s.visual_factory ~= nil and type(s.visual_factory.advance_clock) == "function" then
    s.visual_factory:advance_clock(dt)
  end
  local fac = s.visual_factory
  local misses_before = fac ~= nil and (fac._pool_misses or 0) or 0
  if valid_dt and av ~= nil then
    av:advance(dt)
    if s.spawn_track_active then
      if s.spawn_has_pos and fac ~= nil then
        local delta = (fac._create_unit_count or 0) - s.spawn_create_unit_base
        local cur_c = delta > 0 and delta or 0
        if cur_c > s.spawn_create_unit_count then s.spawn_create_unit_count = cur_c end
      end
      observe_spawn_telemetry(s, av:view(), false)
    end
  end
  if valid_dt and dt > 0 and fac ~= nil and type(fac.step_animations) == "function" then
    fac:step_animations(0)
  end
  -- 仅在本帧未发生新 RenderUnit 缺池创建时执行低预算后台预热，错开战斗创建尖峰。
  if valid_dt and dt > 0 and fac ~= nil and type(fac.step_prewarm) == "function"
    and (fac._pool_misses or 0) == misses_before then
    fac:step_prewarm(dt)
  end
  reconcile_keyboard_keys(s)
  if valid_dt and inp ~= nil then inp:advance(dt) end
  if valid_dt and s.feedback_runtime ~= nil then s.feedback_runtime:advance(sdt) end
  if valid_dt and s.hud_panel ~= nil then s.hud_panel:advance_pulse(sdt) end
  if s.combat_banner ~= nil and s.combat_banner.visible and s.clock_s >= (s.combat_banner.expires_s or 0) then
    hide_combat_banner(s)
  end
  if s.death_hold_active and s.clock_s >= (s.death_hold_until_s or 0) then
    skip_death_hold(s)
  end
  drain_and_apply_feedback(s)
  flush_skill_buffer(s)
  if s.waiting_for_room then
    s.enter_retry_elapsed = s.enter_retry_elapsed + sdt
    if s.enter_retry_elapsed >= ENTER_RETRY_S then
      s.enter_retry_elapsed = 0
      if inp ~= nil then inp:enter_room() end
    end
  end
  pcall(sync_camera, s)
  s.frame_counter = s.frame_counter + 1
  if s.frame_counter >= RES_POLL_FRAMES then
    s.frame_counter = 0
    pcall(refresh_resolution, s)
  end
end

local ClientSessionRoot = Spoke.Epoch.extend("ClientSessionRoot", {
  auto_arm_tick_after_init = false,
  init = function(root, builder)
    local s = root.session

    local function mount(res, code)
      if res == nil then
        s.init_error = code
        error(code, 0)
      end
      builder:on_cleanup(function() pcall(safe_release, res) end)
      return res
    end

    local function mount_remote(ch)
      local ok, r = pcall(RemoteEvent.New, ch)
      return mount(ok and r or nil, "remote_event_unavailable")
    end
    builder:use(s.channel)
    s.command_remote = mount_remote(CH.COMMAND)
    if type(s.command_remote.FireServer) ~= "function" then mount(nil, "remote_event_unavailable") end
    if s.gm_enabled then s.gm_remote = mount_remote(DEV_GM_CHANNEL) end
    local aid = root.options.local_account_id
    if aid == nil then
      aid = resolve_local_account_id()
    else
      aid = Kernel.AccountToken.encode(aid)
    end
    local av = assert(ArenaView.new({
      local_account_id = aid, config = root.options.visual_config, skill_specs = T.SKILLS,
    }))
    s.local_account_id, s.arena_view = aid, av
    s.input = Input.new({ send = function(msg)
      if active_session ~= s then return false, "not_initialized" end
      local ok, err = Bootstrap.send(msg)
      if ok and type(msg) == "table" then
        local mt = msg.type
        if mt == Protocol.MESSAGE_TYPES.DIRECTION_INPUT then
          s.last_input_send_s = s.clock_s
          s.last_input_seq = msg.seq or 0
          if s.arena_view ~= nil then
            s.arena_view:record_local_input(msg.seq or 0, msg.direction_x or 0, msg.direction_y or 0)
          end
          if s.last_input_sample_s ~= nil then
            s.last_input_throttle_ms = math.max(0, (s.clock_s - s.last_input_sample_s) * 1000)
          else
            s.last_input_throttle_ms = 0
          end
        elseif mt == Protocol.MESSAGE_TYPES.SELECT_COLOR or mt == Protocol.MESSAGE_TYPES.CHOOSE_REVIVE then
          s.last_spawn_req_s = s.clock_s
          s.last_spawn_first_snap_ms, s.last_spawn_first_move_ms = nil, nil
          s.spawn_create_unit_base = s.visual_factory ~= nil and (s.visual_factory._create_unit_count or 0) or 0
          s.spawn_create_unit_count = 0
          s.spawn_track_active, s.spawn_has_pos = true, false
        end
      end
      return ok, err
    end }, math.random)
    builder:call(Spoke.Effect.new("client_ui_reconcile", function(effect)
      effect:d(s.sync_rev)
      if s.auto_mount_boot and s.poll_mount ~= nil then
        s.auto_mount_boot = false
        s.poll_mount(0, true)
      end
      if s.relayout_dirty and s.relayout_slots ~= nil then
        s.relayout_dirty = false
        s.relayout_slots()
      end
      if s.reconcile_dirty or s.modal_recheck then
        local holding_death = s.death_hold_active == true and s.clock_s < (s.death_hold_until_s or 0)
        local shopping = s.revive_panel and s.revive_panel:view().shop_source == "color"
        local mode = (shopping or (s.revive_waiting and not holding_death)) and M_REVIVE
          or (not s.color_confirmed and (s.board_open and M_LB or M_COLOR))
          or ((s.in_arena or holding_death) and (s.panel_intent or M_HUD)) or nil
        local full = s.reconcile_dirty
        s.reconcile_dirty, s.modal_recheck = false, false
        sync_panel_mode(s, mode, full)
      end
    end))
    for _, ch in ipairs(SERVER_CHANNELS) do
      local remote = mount_remote(ch)
      mount(safe_connect(remote.OnClientEvent, function(payload)
        local msg = active_session == s and s.channel:receive_wire(payload, ch) or nil
        if msg ~= nil then
          s.channel:enqueue(msg)
          flush_control(s)
        end
      end), "remote_event_unavailable")
    end
    mount(safe_connect(root.frame_signal, function(dt)
      if active_session ~= s or s.tree == nil or s.in_frame then return end
      s.in_frame = true
      pcall(advance, s, dt)
      s.in_frame = false
      flush_control(s)
    end), "frame_update_unavailable")
    builder:on_cleanup(function()
      if active_session == s then
        pcall(clear_move_input, s)
        pcall(set_core_gui_enabled, "Joystick", false)
        pcall(set_core_gui_enabled, "JumpButton", false)
        active_session = nil
      end
      if s.feedback_runtime ~= nil then
        pcall(s.feedback_runtime.dispose, s.feedback_runtime)
        s.feedback_runtime = nil
      end
      release_all(s.cleanups)
      s.tree, s.poll_mount, s.relayout_slots, s.consume, s.visual_factory, s.combat_banner = nil, nil, nil, nil, nil, nil
    end)
    active_session = s
    s._ui_cue_handler = function(cue) apply_ui_feedback_cue(s, cue) end
    s.auto_mount_enabled = root.options.auto_mount == true
    local sound_svc = get_service("SoundService")
    if sound_svc ~= nil or root.options.enable_feedback == true then
      s.feedback_runtime = FeedbackRuntime.new({ meters_to_units = M2U, sound = sound_svc })
    end
    pcall(refresh_resolution, s)
    if root.options.auto_mount == true then
      install_auto_mount(builder, s, root.options.preference_store)
      s.waiting_for_room = true
    end

    s.consume = function(msg)
      local ch = msg.channel
      if ch == CH.SNAPSHOT or ch == CH.EVENT then
        local defer = s._batch_defer_render == true
        -- 进入帧循环后，网络到达瞬间仅同步实体增删（structure_only），已有实体的位姿/外观交由同帧 FrameUpdate 统一刷新，消除 10Hz 双重 update。
        local ok, acc = pcall(av.receive_channel_message, av, msg, defer, not defer and s.update_frame > 0)
        if defer and (ch == CH.EVENT or (ok and acc)) then s._batch_render_dirty = true end
        if ch == CH.SNAPSHOT and (not ok or not acc) then return end
        if ch == CH.EVENT then
          -- 消费 30Hz 实时事件：立即刷新本地技能持有态、触发视听与预缓冲补发，不再干等 10Hz 快照。
          drain_and_apply_feedback(s)
          local v = av:view()
          local ls = find_local_snake_in_view(v)
          if not s.death_hold_active and ls ~= nil and ls.held_skill ~= nil and ls.held_skill ~= s.held_skill then
            s.held_skill = ls.held_skill
            -- 30Hz 拾取事件即时投影到 HUD 右下技能按钮，避免苦等 10Hz 快照才显示图标。
            if s.hud_panel ~= nil then s.hud_panel:Update(v) end
            flush_skill_buffer(s)
          end
        end
        if ch == CH.SNAPSHOT then
          if s.last_snap_recv_s ~= nil then
            s.last_snap_interval_ms = math.max(0, (s.clock_s - s.last_snap_recv_s) * 1000)
          end
          s.last_snap_recv_s = s.clock_s
          s.snap_recv_count = s.snap_recv_count + 1
          sync_view(s, av)
          drain_and_apply_feedback(s)
          if s.spawn_track_active then observe_spawn_telemetry(s, av:view(), true) end
        end
      elseif ch == CH.REVIVE or ch == CH.SHOP then
        Spoke.batch(apply_receipt, s, msg)
      end
      Spoke.batch(s.channel.dispatch, s.channel, msg)
    end
  end,
})

function Bootstrap.init(options)
  if active_session ~= nil then return active_session.control_error == nil, active_session.control_error end
  if pending_render_dispose ~= nil then
    local cleaned, err = dispose_arena_view(pending_render_dispose)
    if not cleaned then return false, err end
  end
  if game == nil or type(game.GetService) ~= "function"
    or RemoteEvent == nil or type(RemoteEvent.New) ~= "function" then
    return false, "host_unavailable"
  end
  local rs = get_service("RunService")
  if rs == nil or rs.FrameUpdate == nil or rs.FrameUpdate.Connect == nil then
    return false, "run_service_unavailable"
  end
  options = type(options) == "table" and options or {}
  ---@type ClientBootstrapSession
  local s = {
    channel = channel, cleanups = {}, sync_rev = Spoke.State.new(0), visual_attached = false, gm_seq = 0, gm_enabled = is_studio_run(rs),
    pending_controls = {}, control_pass = 0, disabled_core_gui_mask = (1 << #DISABLED_CORE_GUI) - 1,
    clock_s = 0, last_input_throttle_ms = 0, last_input_seq = 0, last_snap_interval_ms = 0,
    snap_recv_count = 0, spawn_create_unit_base = 0, spawn_create_unit_count = 0,
    spawn_track_active = false, spawn_has_pos = false, spawn_prev_x = 0, spawn_prev_y = 0,
    update_frame = 0, frame_counter = 0, screen_w = 0, screen_h = 0, waiting_for_room = false, enter_retry_elapsed = 0,
    in_arena = false, color_confirmed = false, revive_waiting = false, release_capture = false, reconcile_dirty = true,
  }
  local root = ClientSessionRoot.new()
  root.session, root.options, root.frame_signal = s, options, rs.FrameUpdate
  local tree, fault = Spoke.SpokeTree.create({
    name = "SpokeTree (Manual)",
    root = root,
    mode = "Manual",
    options = { rollback_on_error = true },
  })
  if fault ~= nil or active_session ~= s then
    if fault == nil then tree:dispose() end
    if channel == s.channel then channel = Channel.new() end
    return false, s.init_error or (fault and tostring(fault)) or "disposed"
  end
  s.tree = tree
  flush_control(s)
  local fail = s.control_error
  if fail == nil and options.auto_mount == true then
    local ok, err = assert(s.input):enter_room()
    if not ok then fail = err or "enter_room_failed" end
  end
  if fail ~= nil then
    Bootstrap.dispose()
    return false, fail
  end
  return true
end

function Bootstrap.dispose()
  local s = active_session
  if s ~= nil then
    pcall(clear_move_input, s)
    pcall(set_core_gui_enabled, "Joystick", false)
    pcall(set_core_gui_enabled, "JumpButton", false)
  end
  active_session = nil
  local cleaned, err = true, nil
  if pending_render_dispose ~= nil then cleaned, err = dispose_arena_view(pending_render_dispose) end
  if s ~= nil and s.tree ~= nil then
    s.tree:dispose()
  else
    channel:dispose()
  end
  channel = Channel.new()
  if pending_render_dispose ~= nil then
    return false, pending_render_dispose_error or err or "render_dispose_failed"
  end
  return cleaned, err
end

function Bootstrap.view()
  local s = active_session
  return (s and s.arena_view) and s.arena_view:view() or nil
end

-- 返回客户端 Click-to-Photon 轻量延迟与渲染实例化计数副本（仅低频观测调用，不参与热路径）。
function Bootstrap.telemetry()
  local s = active_session
  if s == nil then return nil end
  local fac = s.visual_factory
  local pred = s.arena_view ~= nil and s.arena_view:prediction_stats() or nil
  return {
    clock_s = s.clock_s,
    last_input_seq = s.last_input_seq,
    last_input_throttle_ms = s.last_input_throttle_ms,
    last_snap_interval_ms = s.last_snap_interval_ms,
    snap_recv_count = s.snap_recv_count,
    last_spawn_first_snap_ms = s.last_spawn_first_snap_ms,
    last_spawn_first_move_ms = s.last_spawn_first_move_ms,
    spawn_create_unit_count = s.spawn_create_unit_count,
    total_create_unit_count = fac ~= nil and (fac._create_unit_count or 0) or 0,
    pool_hits = fac ~= nil and (fac._pool_hits or 0) or 0,
    pool_misses = fac ~= nil and (fac._pool_misses or 0) or 0,
    pool_size = fac ~= nil and (fac._pool_size or 0) or 0,
    pool_evicts = fac ~= nil and (fac._pool_evicts or 0) or 0,
    prediction_active = pred ~= nil and pred.active == true or false,
    reconcile_count = pred ~= nil and pred.reconcile_count or 0,
    last_reconcile_err_m = pred ~= nil and pred.last_reconcile_err_m or 0,
    max_reconcile_err_m = pred ~= nil and pred.max_reconcile_err_m or 0,
    remote_jitter_ticks = pred ~= nil and pred.remote_jitter_ticks or 0,
    remote_buffer_delay_ms = pred ~= nil and pred.remote_buffer_delay_ms or 0,
  }
end

function Bootstrap.input() return active_session ~= nil and active_session.input or nil end

function Bootstrap.feedback_stats()
  local s = active_session
  return (s and s.feedback_runtime) and s.feedback_runtime:stats() or nil
end

function Bootstrap.on_message(listener) return channel:on_message(listener) end

function Bootstrap.send(message)
  if active_session == nil then return false, "not_initialized" end
  return active_session.channel:send(active_session.command_remote, message)
end

-- 编辑器试玩期 GM 指令下发：走独立 GM 通道，非 Studio 环境直接拒绝。
function Bootstrap.send_gm(fields)
  local s = active_session
  if s == nil then return false, "not_initialized" end
  if not s.gm_enabled then return false, "gm_disabled" end
  if s.gm_remote == nil then return false, "gm_unavailable" end
  s.gm_seq = s.gm_seq + 1
  local payload = {}
  if type(fields) == "table" then
    for k, v in pairs(fields) do payload[k] = v end
  end
  payload.request_id = "gmc-" .. tostring(s.gm_seq)
  local msg, err = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, s.gm_seq, payload)
  if msg ~= nil then msg, err = Protocol.encode_envelope(msg) end
  if msg == nil then return false, err end
  s.gm_remote:FireServer(msg)
  return true
end

local function make_ui_factory(parent, s, auto_s)
  local world = resolve_world(false)
  if game == nil or world == nil or type(world.CreateUnit) ~= "function" or Vector2 == nil then
    return nil, "ui_unavailable"
  end
  if parent == nil then
    local err
    parent, err = resolve_ui_root()
    if parent == nil then return nil, err end
  end
  local w, h
  if auto_s == nil then w, h = read_device_resolution() end
  return new_ui_factory(parent, world, w or (s and s.screen_w) or 0, h or (s and s.screen_h) or 0, auto_s)
end

function Bootstrap.create_ui_factory(parent)
  local fac, err = make_ui_factory(parent, active_session)
  if fac ~= nil and active_session ~= nil then retain(active_session.cleanups, EuiUiFactory.dispose, fac) end
  return fac, err
end

local function submit_revive(s, panel, send, begin, key)
  if s == nil or active_session ~= s or s.input == nil or s.revive_sending then return end
  s.revive_sending = true
  local ok, sent, _, msg = pcall(send, s.input, key)
  s.revive_sending = false
  if ok and sent and active_session == s and type(msg) == "table" and msg.request_id ~= nil then
    begin(panel, key, msg.request_id)
  end
  flush_control(s)
  if not ok then error(sent, 0) end
end

local PANEL_CREATORS = {
  create_hud = function(s, fac)
    return UiKit.HudPanel.new(fac, {
      on_cast_skill = function()
        if s == nil or active_session ~= s then return end
        return try_cast_held_skill(s, s.skill_input)
      end,
    })
  end,
  create_color_panel = function(s, fac)
    ---@type ClientColorPanel
    local p
    p = UiKit.ColorPanel.new(fac, {
      palette = ArenaViewApi.Config.PALETTE,
      preferred_color = s and last_color_by_account[s.local_account_id],
      on_shop = function()
        if s ~= nil and active_session == s and s.active_ui_mode == M_COLOR
          and s.revive_panel and s.revive_panel:open_color_shop() then
          mark_sync(s)
          flush_control(s)
        end
      end,
      on_select = function(ci)
        if s == nil or active_session ~= s or s.input == nil then return end
        local ok, _, msg = s.input:select_color(ci)
        if ok and msg ~= nil and msg.request_id ~= nil then
          p:begin_select(ci, msg.request_id)
          flush_control(s)
        end
      end,
    })
    return p
  end,
  create_leaderboard_panel = function(s, fac, scope)
    local p = UiKit.LeaderboardPanel.new(fac, {
      on_close = scope and function() close_leaderboard(s) end,
      on_coins = function()
        if s and active_session == s and s.input then s.input:request_leaderboards(true) end
      end,
    })
    if s ~= nil then subscribe_channel(s, fac, CH.LEADERBOARD, function(msg) p:apply_message(msg) end) end
    return p
  end,
  create_revive_panel = function(s, fac, scope)
    ---@type ClientRevivePanel
    local p
    p = UiKit.RevivePanel.new(fac, {
      on_color_back = function()
        if s ~= nil and active_session == s then
          mark_sync(s)
          flush_control(s)
        end
      end,
      on_revive = function(m) submit_revive(s, p, Input.choose_revive, p.begin_revive, m) end,
      on_purchase = function(pr) submit_revive(s, p, Input.purchase_request, p.begin_purchase, pr) end,
    })
    if scope == nil and s ~= nil then subscribe_channel(s, fac, CH.REVIVE, function(msg) p:apply_receipt(msg) end) end
    return p
  end,
}

for name, create in pairs(PANEL_CREATORS) do
  Bootstrap[name] = function(parent)
    local s = active_session
    local fac, err = make_ui_factory(parent, s)
    if fac == nil then return nil, err end
    fac._dedicated_panel = true
    local ok, res = pcall(function()
      ---@type table?
      local p = create(s, fac)
      assert(p)
      p:Init()
      if name == "create_leaderboard_panel" and s ~= nil then p:set_visible(false) end
      if p.dispose ~= nil then retain(fac._cleanups, p.dispose, p) end
      if s ~= nil and active_session == s then retain(s.cleanups, EuiUiFactory.dispose, fac) end
      if s == nil or active_session == s then
        local w, h = fac._layout.width, fac._layout.height
        if valid_resolution(w) and valid_resolution(h) and not p:Relayout(w, h) then error("panel_layout_failed", 0) end
        if s ~= nil and s.arena_view ~= nil then p:Update(s.arena_view:view()) end
        if p._projection_clean ~= nil and not p:_projection_clean() then error("panel_sync_failed", 0) end
      end
      return p
    end)
    if ok and s ~= nil and active_session == s and not fac._disposed then flush_control(s) end
    if not ok or fac._disposed or (s ~= nil and active_session ~= s) then
      fac:dispose()
      return nil, (ok or (s ~= nil and active_session ~= s)) and "panel_disposed" or tostring(res)
    end
    return res
  end
end

function Bootstrap.create_visual_factory(options)
  local world = resolve_world(false)
  if world == nil or type(world.CreateUnit) ~= "function" or Vector3 == nil or Color3 == nil then
    return nil, "visual_unavailable"
  end
  local o = type(options) == "table" and options or {}
  local m2u = (type(o.meters_to_units) == "number" and o.meters_to_units > 0) and o.meters_to_units or M2U
  -- 启动一次性自验证：确认 12 参 CFrame.New 等价后启用零表分配快路径，否则平滑回退到 Position 写入。
  local cf12_new = PickupPose.verify_cframe12_fastpath(CFrame) and CFrame.New or nil
  local scene = get_service("SceneGui")
  local skills = scene and scene.EuiManager and {
    manager = scene.EuiManager, world = world, cleanups = {}, free = {}, count = 0, next_id = 0,
  }
  if skills then
    for _ = 1, SCENE_SKILL_POOL_LIMIT do
      local slot = SceneSkills.create(skills)
      if slot ~= nil then skills.free[#skills.free + 1] = slot end
    end
    local count = #skills.free
    for i = 1, math.floor(count / 2) do
      skills.free[i], skills.free[count - i + 1] = skills.free[count - i + 1], skills.free[i]
    end
  end
  return {
    _scene_skills = skills,
    _parent = o.parent, _world = world, _meters_to_units = m2u,
    _anim_time_s = 0, _animated_handles = {}, _cframe12_new = cf12_new,
    _pool_buckets = {}, _pool_capacity = RENDER_POOL_CAPACITY, _pool_size = 0, _pool_seq = 0, _frame = 0,
    _pool_failed_destroy = nil, _disposing = false,
    _create_unit_count = 0, _pool_hits = 0, _pool_misses = 0, _pool_evicts = 0,
    _successful_creates = 0, _prewarm_idx = 1, _prewarm_done = false,
    create = create_render_handle, advance_clock = advance_visual_clock, step_animations = step_visual_animations,
    step_prewarm = step_visual_prewarm, dispose = dispose_visual_pool,
  }
end

local function attach_visual(s, opts, do_retain)
  if s == nil or s.arena_view == nil then return nil, "not_initialized" end
  if s.visual_attached and opts == nil then return true end
  local fac, err
  if type(opts) == "table" and (type(opts.create) == "function" or opts.factory ~= nil) then
    fac = type(opts.create) == "function" and opts or opts.factory
  else
    fac, err = Bootstrap.create_visual_factory(opts)
  end
  if fac == nil then return nil, err or "visual_unavailable" end
  if type(fac) ~= "table" or type(fac.create) ~= "function" then return nil, "invalid_visual_factory" end
  local attached, aerr = s.arena_view:attach_factory(fac)
  if not attached then return nil, aerr end
  s.visual_factory = fac
  if do_retain and not s.visual_attached then
    retain(s.cleanups, dispose_arena_view, s.arena_view)
    s.visual_attached = true
  end
  return true
end

function Bootstrap.attach_visual_factory(options) return attach_visual(active_session, options, true) end

local function create_combat_banner(_, fac)
  local bg = fac:create_image("combat_banner_bg", {
    image = T.ASSET.ROUND_RECT, color = BANNER_KILL_BG, opacity = 0.92,
    stretch = T.STRETCH.BUTTON, z_order = T.Z.TOAST,
  })
  if bg == nil then return nil end
  local lbl = fac:create_label("combat_banner_text", {
    parent = bg, text = "", color = T.COLOR.HUD_TEXT, bold = true,
    font_size = T.FONT_SIZE.SUBTITLE, align_h = "center", align_v = "center", z_order = T.Z.TOAST,
  })
  if lbl == nil then return nil end
  lbl._fill_parent = true
  bg:set_visible(false)
  lbl:set_visible(false)
  return { bg = bg, label = lbl, visible = false, expires_s = 0 }
end

local function relayout_slot(slot, frame, w, h)
  if not valid_resolution(w) or not valid_resolution(h) or (slot.lw == w and slot.lh == h) then return end
  if not slot.control then
    slot.res:Relayout(w, h)
  else
    UiKit.Layout.compute_into(w, h, frame)
    local rect = frame[slot.key]
    local box = slot.banner and slot.res.bg or slot.res
    local label = slot.banner and slot.res.label or slot.res
    local size = slot.banner and T.FONT_SIZE.SUBTITLE or T.FONT_SIZE.BUTTON
    slot.fac:set_layout_size(w, h)
    box:set_position(rect.x, rect.y)
    box:set_size(rect.w, rect.h)
    label:set_font_size(LayoutUtil.scaled_font(size, frame.scale, UiKit.Layout.MIN_FONT_SIZE))
  end
  slot.lw, slot.lh = w, h
end

install_auto_mount = function(builder, s, store)
  -- 保留极简 Dock 托管动态槽位：冷启动延迟补挂发生在 Init 之后，必须经 Dock 创建未封存子 scope。
  local loaded, saved = pcall(function() return store and store:read() end)
  local dock, frame, PC = builder:call(Spoke.Dock.new("client_slots")), UiKit.Layout.new_frame(loaded and saved), PANEL_CREATORS
  local preferences = Spoke.State.new(frame.preferences)
  local function change_preferences(value)
    if active_session ~= s then return end
    if not s.right_joystick then value.handedness = "right" end
    local mirrored = value.handedness == "left"
    if s.mirrored ~= mirrored then
      s.mirrored = mirrored
      if s.move_input then steer(s, s.move_input, 0, 0) end
      mark_sync(s)
    end
    frame.preferences = value
    preferences:set(value)
    if store then pcall(function() store:write(UiKit.Layout.preferences(value)) end) end
  end
  local function set_right_hand_preference()
    local value = UiKit.Layout.preferences(frame.preferences)
    value.handedness = "right"
    if s.mirrored then
      s.mirrored = false
      if s.move_input ~= nil then steer(s, s.move_input, 0, 0) end
    end
    frame.preferences = value
    preferences:set(value)
    if store then pcall(function() store:write(UiKit.Layout.preferences(value)) end) end
  end
  ---@type table[]
  local slots = {
    { key = "leaderboard_panel", create = PC.create_leaderboard_panel }, { key = "hud_panel", create = PC.create_hud },
    { key = "color_panel", create = PC.create_color_panel }, { key = "revive_panel", create = PC.create_revive_panel },
    { key = "move_input", create = mount_move_input, native = true },
    { key = "skill_input", create = mount_skill_input, native = true },
    { key = "leaderboard_toggle", create = function(_, f) return create_leaderboard_toggle(s, f) end, control = true },
    { key = "combat_banner", create = create_combat_banner, control = true, banner = true },
  }
  if s.gm_enabled then slots[#slots + 1] = { key = "gm_panel", create = create_gm_panel } end

  local function try_mount(key, fn)
    local ok, err = pcall(dock.call, dock, key, Spoke.LambdaEpoch.new(fn))
    if not ok then
      dock:drop(key)
      print("client mount " .. key .. ": " .. tostring(err))
    end
    return ok
  end

  local function mount_ui(slot, parent, scope)
    if slot.native then
      local res = slot.create(s, scope)
      assert(res, "ui_slot_unavailable")
      slot.res = res
      return
    end
    local fac = assert(make_ui_factory(parent, s, s))
    scope:use(fac)
    fac.layout_frame = frame
    fac.layout_preferences = preferences
    if slot.key == "hud_panel" then
      fac.change_preferences = change_preferences
      s.set_right_hand_preference = set_right_hand_preference
      local mounted, failure = pcall(mount_right_joystick, s, fac)
      if not mounted then print("右侧摇杆不可用：" .. tostring(failure)) end
      s.right_joystick = fac.right_joystick
      if not s.right_joystick and frame.preferences.handedness == "left" then
        set_right_hand_preference()
      end
      s.mirrored = frame.preferences.handedness == "left"
    elseif slot.key == "color_panel" then
      fac.change_preferences = change_preferences
      fac.right_joystick = s.right_joystick
    end
    fac._slot_key, fac._dedicated_panel = slot.key, not slot.control
    local res, err = slot.create(s, fac, scope)
    assert(res, err or "ui_slot_unavailable")
    if not slot.control then
      res:Init()
      retain(fac._cleanups, res.dispose, res)
      res:attach_spoke(scope)
      if slot.key == "gm_panel" then
        res:set_mode(false, false)
      else
        res:set_visible(false)
      end
    end
    slot.res, slot.fac, s[slot.key] = res, fac, res
    relayout_slot(slot, frame, s.screen_w, s.screen_h)
  end

  s.relayout_slots = function()
    for _, slot in ipairs(slots) do
      if not slot.native and slot.res ~= nil then
        local ok, err = pcall(relayout_slot, slot, frame, s.screen_w, s.screen_h)
        if not ok then print("client relayout " .. slot.key .. ": " .. tostring(err)) end
      end
    end
  end
  local elapsed, visual_at, ui_at, remaining = 0.0, 0.0, 0.0, #slots

  s.poll_mount = function(dt, is_boot)
    elapsed = elapsed + dt
    if not s.visual_attached and elapsed >= visual_at then
      local fac = Bootstrap.create_visual_factory()
      if fac ~= nil and not try_mount("world_renderer", function(scope)
        local av = assert(s.arena_view)
        assert(attach_visual(s, fac))
        scope:on_cleanup(function() dispose_arena_view(av) end)
        s.visual_attached = true
      end) then visual_at = elapsed + MOUNT_RETRY_S end
    end
    if remaining > 0 and elapsed >= ui_at then
      local parent = resolve_ui_root()
      if parent ~= nil then
        sync_disabled_core_gui(s)
        pcall(refresh_resolution, s)
        ui_at = elapsed + MOUNT_RETRY_S
        for _, slot in ipairs(slots) do
          if slot.res == nil and try_mount(slot.key, function(scope) mount_ui(slot, parent, scope) end) then
            remaining = remaining - 1
          end
        end
        Spoke.batch(write_panel_states, s, assert(s.arena_view):view())
        s.reconcile_dirty = true
        if not is_boot then s.sync_rev:set(s.sync_rev:now() + 1) end
      end
    end
    if remaining == 0 and s.visual_attached then s.poll_mount = nil end
  end
  s.auto_mount_boot = true
end

return Bootstrap
