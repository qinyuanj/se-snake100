-- 客户端离线引擎桩：提供 3D RenderUnit、EUI 与完整引擎三套入口（静态 _G.* 读写）。
local ArenaConfig = require("client.arena_view.api").Config
local Signal = require("tests.support.fake_services").Signal

local FakeWorld = {}
local WHITE_RGB, DEFAULT_TINT = { r = 255, g = 255, b = 255 }, { r = 247, g = 161, b = 161 }
local SECONDARY_COLORS = { ModelColor2 = true, ModelColor3 = true, ModelColor4 = true }

local function copy_rgb(c)
  c = type(c) == "table" and c or WHITE_RGB
  return { r = c.r, g = c.g, b = c.b }
end

local function copy_fields(values, extra)
  local out = extra or {}
  if type(values) == "table" then
    for k, v in pairs(values) do out[k] = v end
  end
  return out
end

local function ctor(keys, tbl, field, fake, tag)
  return function(...)
    if tbl ~= nil and field ~= nil then tbl[field] = (tbl[field] or 0) + 1 end
    local out = {}
    for i = 1, #keys do out[keys[i]] = select(i, ...) end
    if tag ~= nil and fake ~= nil and fake.tag_engine_type ~= nil then fake:tag_engine_type(out, tag) end
    return out
  end
end

local function make_cframe_obj(x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22)
  local cf = {
    x = x or 0, y = y or 0, z = z or 0,
    r00 = r00 or 1, r01 = r01 or 0, r02 = r02 or 0,
    r10 = r10 or 0, r11 = r11 or 1, r12 = r12 or 0,
    r20 = r20 or 0, r21 = r21 or 0, r22 = r22 or 1,
  }
  function cf:GetComponents()
    return self.x, self.y, self.z,
      self.r00, self.r01, self.r02,
      self.r10, self.r11, self.r12,
      self.r20, self.r21, self.r22
  end
  return cf
end

local function make_math_ctors(tbl, fake, vec3_class)
  return {
    Vector2 = { New = ctor({ "x", "y" }, tbl, "vector2_calls") },
    Vector3 = { New = ctor({ "x", "y", "z" }, tbl, "vector3_calls", fake, vec3_class) },
    Vector4 = { New = ctor({ "x", "y", "z", "w" }) },
    Color = { New = ctor({ "r", "g", "b", "a" }) },
    Color3 = { FromRGB = ctor({ "r", "g", "b" }) },
    CFrame = {
      New = function(x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22)
        if tbl ~= nil then tbl.cframe_new_calls = (tbl.cframe_new_calls or 0) + 1 end
        return make_cframe_obj(x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22)
      end,
      LookAlong = ctor({ "position", "direction", "up" }, tbl, "cframe_lookalong_calls"),
    },
  }
end

local function default_ui_enums(fake)
  local cur = (fake ~= nil and fake.enums ~= nil and fake.enums.CurrencyType) or { GALLERY = 0, GOLD = 1 }
  return {
    SkinSlotIndex = { ALL = 0, SLOT_1 = 0 }, ModelColorIndex = { MODEL_COLOR_1 = 1 }, CurrencyType = cur,
    CameraMode = { NONE = 0, EGGY = 1, SCRIPTABLE = 2, FOLLOW = 3 },
    CoreGuiType = {
      Joystick = 1, JumpButton = 2, RollButton = 3, RushButton = 4,
      LiftButton = 5, BattleButton = 6, ResetButton = 7,
    },
    UserInputType = { None = 0, MouseButton1 = 1, Keyboard = 6, Touch = 7 },
    KeyCode = { W = 87, A = 65, S = 83, D = 68, Space = 32, Escape = 27 },
    TextFontType = { YUANTI_REGULAR = "regular", YUANTI_BOLD = "bold" },
    EUITextHorizontalAlignment = { Left = 0, Center = 1, Right = 2 },
    EUITextVerticalAlignment = { Top = 0, Center = 1, Bottom = 2 },
  }
end

local function make_unit(unit_type, values, world, is_engine, on_mesh)
  local cc = {}
  local u = copy_fields(values, {
    unit_type = unit_type, values = values, mesh_attempts = {}, color_calls = cc, destroyed = false,
    destroy_calls = 0, ModelAlpha = values.ModelAlpha or 1, UseSkinList = false,
    ModelColor1 = copy_rgb(values.ModelColor1 or DEFAULT_TINT),
  })

  function u.SetSlotModelColor(_, s, i, c) cc[#cc + 1] = { slot = s, color_index = i, color = c } end

  function u.PivotTo(_, cf)
    u.CFrame = cf
    u.pivot_to_calls = (u.pivot_to_calls or 0) + 1
    if type(cf) == "table" and cf.x ~= nil then
      if type(u.Position) == "table" then
        u.Position.x, u.Position.y, u.Position.z = cf.x, cf.y, cf.z
      else
        u.Position = { x = cf.x, y = cf.y, z = cf.z }
      end
    end
  end

  function u.GetPivot()
    if u.CFrame ~= nil then return u.CFrame end
    local p = u.Position or { x = 0, y = 0, z = 0 }
    return make_cframe_obj(p.x, p.y, p.z)
  end

  function u.Destroy()
    u.destroy_calls = u.destroy_calls + 1
    if not u.destroyed then
      u.destroyed = true
      if world ~= nil then world.destroy_count = world.destroy_count + 1 end
    end
  end

  function u.SetRenderMeshWithDefaultSkin(_, mesh_id)
    u.mesh_attempts[#u.mesh_attempts + 1] = mesh_id
    if world ~= nil and world.fail_meshes[mesh_id] then error("missing mesh: " .. tostring(mesh_id)) end
    u.mesh_id, u.RenderMeshId = mesh_id, mesh_id
    if on_mesh ~= nil then return on_mesh(u, mesh_id) end
    if is_engine then
      local ok = mesh_id ~= "custom://missing"
      u.SkinId = ok and ("fake://skin/" .. tostring(mesh_id)) or "official://skin/0"
      return ok
    end
  end

  return u
end

local function install_render_unit(world, values)
  local store

  local function update_size()
    local spec = ArenaConfig.MESH_SPECS and ArenaConfig.MESH_SPECS[store.RenderMeshId]
    local base, scale = spec and spec.size or { x = 1, y = 1, z = 1 }, store.Scale or { x = 1, y = 1, z = 1 }
    store.Size = { x = base.x * (scale.x or 0), y = base.y * (scale.y or 0), z = base.z * (scale.z or 0) }
  end

  local function on_mesh(_, mesh_id)
    local missing = world.missing_skin_meshes and world.missing_skin_meshes[mesh_id]
    local spec = not missing and ArenaConfig.MESH_SPECS and ArenaConfig.MESH_SPECS[mesh_id]
    store.SkinId = missing and "official://skin/0" or ((spec and spec.skin) or ("fake://skin/" .. tostring(mesh_id)))
    local tint = spec and spec.tint1 or WHITE_RGB
    store.default_tint1, store.ModelColor1, store.rendered_color1 = copy_rgb(tint), copy_rgb(tint), copy_rgb(tint)
    if missing then
      store.Size = { x = 1, y = 1, z = 1 }
    else
      update_size()
    end
    return true
  end

  store = make_unit("RenderUnit", values, world, false, on_mesh)
  store.RenderMeshId, store.SkinId, store.Size = nil, "", { x = 1, y = 1, z = 1 }
  store.Scale, store.model_color1_writes, store.secondary_slot_writes = values.Scale or { x = 1, y = 1, z = 1 }, 0, 0
  store.pivot_to_calls = 0
  function store.PivotTo(_, cf)
    if world.on_write ~= nil then world.on_write(store, "PivotTo", cf) end
    store.CFrame = cf
    store.pivot_to_calls = store.pivot_to_calls + 1
    if type(cf) == "table" and cf.x ~= nil then
      if type(store.Position) == "table" then
        store.Position.x, store.Position.y, store.Position.z = cf.x, cf.y, cf.z
      else
        store.Position = { x = cf.x, y = cf.y, z = cf.z }
      end
    end
  end
  for k in pairs(SECONDARY_COLORS) do store[k] = copy_rgb(WHITE_RGB) end
  store.default_tint1, store.rendered_color1, store.rendered_alpha =
    copy_rgb(DEFAULT_TINT), copy_rgb(store.ModelColor1), store.ModelAlpha
  update_size()

  local proxy = {}
  return setmetatable(proxy, {
    __index = function(_, key)
      if world.on_read ~= nil then world.on_read(proxy, key) end
      return store[key]
    end,

    __newindex = function(_, key, value)
      if world.on_write ~= nil then world.on_write(proxy, key, value) end
      store[key] = value
      if key == "ModelColor1" then
        store.model_color1_writes, store.rendered_color1 = store.model_color1_writes + 1, value
      elseif SECONDARY_COLORS[key] then
        -- 实机约束：写槽 2~4 触发原生皮肤重载，把槽 1 重置为默认色。
        store.rendered_color1 = copy_rgb(store.default_tint1)
        store.secondary_slot_writes = store.secondary_slot_writes + 1
      elseif key == "ModelAlpha" then
        store.rendered_alpha = value
      elseif key == "Scale" then
        update_size()
      end
    end,
  })
end

local function make_eui_node(state, unit_type, values, wrap_writes)
  local n = copy_fields(values, {
    unit_type = unit_type, OnClicked = Signal.new(), OnValueChanged = Signal.new(),
    OnTouchBegan = Signal.new(), OnTouchMoved = Signal.new(), OnTouchEnded = Signal.new(),
  })
  n.Position, n.Size = n.Position or { x = 0, y = 0 }, n.Size or { x = 0, y = 0 }

  function n.fire_click() n.OnClicked:Fire() end

  function n.Destroy() n.destroyed = true end

  function n.RemoveFromParent() n.removed_from_parent, n.Parent, state.removed = true, nil, state.removed + 1 end

  local exposed = wrap_writes and setmetatable({}, {
    __index = n,
    __newindex = function(_, k, v)
      if state.on_write ~= nil then state.on_write(n.Name, k, v, n) end
      n[k] = v
    end,
  }) or n
  state.created[#state.created + 1] = exposed
  local name = values ~= nil and values.Name or nil
  if name ~= nil then
    state.by_name[name] = exposed
    if unit_type == "EUITextLabel" and type(name) == "string" and name:sub(-5) == "_text" and values.Parent ~= nil then
      state.buttons[#state.buttons + 1] = values.Parent
    end
  end
  return exposed
end

local UiState = {}
UiState.__index = UiState

function UiState:find(name, live_only)
  for i = 1, #self.created do
    local n = self.created[i]
    if n.Name == name and (not live_only or (not n.removed_from_parent and not n.destroyed)) then return n end
  end
  return nil
end

function UiState:find_live(name) return self:find(name, true) end

function UiState:require_node(name) return assert(self:find(name), "缺少宿主节点: " .. tostring(name)) end

local function make_ui_state(fake, opts, default_acc)
  if type(opts) == "table" and opts.x ~= nil and opts.y ~= nil then opts = { resolution = opts } end
  opts = opts or {}
  local root, res = { kind = "EUIRootNode" }, opts.resolution or { x = 1280, y = 720 }
  local gui = {
    EuiManager = {
      GetRootNode = function() return root end,

      GetDeviceResolution = function() return res end,
    },
  }
  local acc = opts.account_id
  if acc == nil then acc = default_acc end
  if acc == nil and fake.local_player ~= nil then
    fake.local_player.PlayerGui = gui
    if fake.players_service ~= nil then fake.players_service.LocalPlayer = fake.local_player end
  else
    fake.services.Players = { LocalPlayer = { UserId = acc or "acc-1", PlayerGui = gui } }
  end
  local created = {}
  return setmetatable({
    root = root, created = created, nodes = created, by_name = {}, buttons = {},
    removed = 0, vector2_calls = 0, resolution = res, on_write = opts.on_write,
  }, UiState), opts
end

-- 静态点号安装与 LIFO 恢复：仅保存并仅恢复 patch 中非 nil 的全局字段，严禁动态索引全局表。
local function apply_globals(mask, w, v2, v3, v4, c, c3, cf, en)
  if mask.World ~= nil then _G.World = w end
  if mask.Vector2 ~= nil then _G.Vector2 = v2 end
  if mask.Vector3 ~= nil then _G.Vector3 = v3 end
  if mask.Vector4 ~= nil then _G.Vector4 = v4 end
  if mask.Color ~= nil then _G.Color = c end
  if mask.Color3 ~= nil then _G.Color3 = c3 end
  if mask.CFrame ~= nil then _G.CFrame = cf end
  if mask.Enums ~= nil then _G.Enums = en end
end

local function install_globals(p, on_restore)
  local pw, pv2, pv3, pv4 = _G.World, _G.Vector2, _G.Vector3, _G.Vector4
  local pc, pc3, pcf, pen = _G.Color, _G.Color3, _G.CFrame, _G.Enums
  apply_globals(p, p.World, p.Vector2, p.Vector3, p.Vector4, p.Color, p.Color3, p.CFrame, p.Enums)
  return function()
    apply_globals(p, pw, pv2, pv3, pv4, pc, pc3, pcf, pen)
    if on_restore ~= nil then on_restore() end
  end
end

-- options.vector3_class_name 可选：设置后经 FakeHost:tag_engine_type 标记向量类名。
function FakeWorld.install(fake, options)
  options = options or {}
  fake.enums.SkinSlotIndex, fake.enums.ModelColorIndex = { ALL = 0, SLOT_1 = 1 }, { MODEL_COLOR_1 = 1 }
  local world = {
    created = {}, destroy_count = 0, vector3_calls = 0, cframe_lookalong_calls = 0,
    fail_meshes = {}, missing_skin_meshes = {}, camera = { Pitch = 0, Distance = 0 },
  }
  local c = make_math_ctors(world, fake, options.vector3_class_name)
  return world, install_globals({
    Vector3 = c.Vector3, Color3 = c.Color3, CFrame = c.CFrame,
    World = {
      CurrentCamera = world.camera,
      CreateUnit = function(_, ut, v)
        v = v or {}
        local u = ut == "RenderUnit" and install_render_unit(world, v) or make_unit(ut, v, world, false)
        world.created[#world.created + 1] = u
        return u
      end,
    },
  })
end

-- 安装 EUI 宿主桩（供面板宿主单测共用）；全部 _G 字段显式静态点号保存与恢复。
function FakeWorld.install_ui(fake, opts)
  local ui, cfg = make_ui_state(fake, opts, "acc-1")
  local c = make_math_ctors(ui, fake, nil)
  local patch = {
    Vector2 = c.Vector2, Color = c.Color,
    World = { CreateUnit = function(_, ut, v) return make_eui_node(ui, ut, v or {}, cfg.track_writes ~= false) end },
  }
  if cfg.with_enums ~= false then patch.Enums = default_ui_enums(fake) end
  return ui, install_globals(patch)
end

-- 安装 3D RenderUnit + EUI 完整引擎桩（供 real_engine_adapter_test 共用）。
function FakeWorld.install_engine(fake, opts)
  local state, cam = make_ui_state(fake, opts, nil), { Pitch = 0, Yaw = 0, Distance = 0, FieldOfView = 60 }
  state.camera, state.render_units, fake.services.World = cam, {}, { CurrentCamera = cam }
  local ctors = make_math_ctors(state, fake, nil)
  ctors.Enums = default_ui_enums(fake)
  fake.services.SceneGui = { EuiManager = {
    CreateSceneNodeAtPosition = function(_, position, info)
      assert(type(position.z) == "number")
      for _, field in ipairs({ "Anchor", "Size" }) do
        local prop = info and info[field]
        assert(not prop or #prop == 2, "SE 场景节点配置按数组读取 " .. field)
      end
      local node = make_eui_node(state, "EUISceneNode", info or {}, false)
      node.Position = position
      return node
    end,
  } }
  local core_gui = {}
  for _, v in pairs(ctors.Enums.CoreGuiType) do core_gui[v] = true end
  local starter_gui = {
    SetCoreGuiEnabled = function(_, gui_type, enabled) core_gui[gui_type] = enabled == true end,
    GetCoreGuiEnabled = function(_, gui_type) return core_gui[gui_type] == true end,
  }
  local uis = {
    JoystickStart = Signal.new(),
    JoystickMove = Signal.new(),
    JoystickEnd = Signal.new(),
    ClickEggyJump = Signal.new(),
    InputBegan = Signal.new(),
    InputEnded = Signal.new(),
    _move_vec = { x = 0, y = 0 },
    _move_len = 0,
    _keys_down = {},
  }
  local move_fire, end_fire = uis.JoystickMove.Fire, uis.JoystickEnd.Fire
  local began_fire, ended_fire = uis.InputBegan.Fire, uis.InputEnded.Fire
  function uis.JoystickMove:Fire(x, y, len)
    uis._move_vec.x, uis._move_vec.y = type(x) == "number" and x or 0, type(y) == "number" and y or 0
    uis._move_len = type(len) == "number" and len or 0
    move_fire(self, x, y, len)
  end
  function uis.JoystickEnd:Fire(...)
    uis._move_vec.x, uis._move_vec.y, uis._move_len = 0, 0, 0
    end_fire(self, ...)
  end
  local function read_key_input(obj) return obj.UserInputType, obj.KeyCode end
  local kb_type = ctors.Enums.UserInputType.Keyboard
  function uis.InputBegan:Fire(input_obj, processed)
    if type(input_obj) == "table" and processed ~= true then
      local ok, uit, kc = pcall(read_key_input, input_obj)
      if ok and kc ~= nil and (uit == nil or uit == kb_type) then uis._keys_down[kc] = true end
    end
    began_fire(self, input_obj, processed)
  end
  function uis.InputEnded:Fire(input_obj, processed)
    if type(input_obj) == "table" then
      local ok, uit, kc = pcall(read_key_input, input_obj)
      if ok and kc ~= nil and (uit == nil or uit == kb_type) then uis._keys_down[kc] = false end
    end
    ended_fire(self, input_obj, processed)
  end
  function uis:GetJoystickMoveVector() return self._move_vec end
  function uis:GetJoystickMoveLength() return self._move_len end
  function uis:IsKeyDown(key_code) return self._keys_down[key_code] == true end
  state.core_gui, state.starter_gui, state.user_input_service = core_gui, starter_gui, uis
  fake.services.StarterGui, fake.services.UserInputService = starter_gui, uis
  local with_fb = type(opts) == "table" and opts.with_feedback_host == true
  if with_fb then
    state.effect_units, state.audio_calls = {}, {}
    fake.services.SoundService = {
      PlayLocalSound = function(_, id, vol, pitch)
        state.audio_calls[#state.audio_calls + 1] = { mode = "local", id = id, volume = vol, pitch = pitch }
        return true
      end,
      Play2D = function(_, id, vol, pitch)
        state.audio_calls[#state.audio_calls + 1] = { mode = "2d", id = id, volume = vol, pitch = pitch }
        return true
      end,
      Play3D = function(_, id, pos, dur, vol, pitch)
        state.audio_calls[#state.audio_calls + 1] = {
          mode = "3d", id = id, pos = pos, dur = dur, volume = vol, pitch = pitch,
        }
        return true
      end,
    }
  end
  ctors.World = {
    CurrentCamera = cam,
    CreateUnit = function(_, ut, v)
      if ut == "RenderUnit" then
        local u = make_unit(ut, v or {}, nil, true)
        state.render_units[#state.render_units + 1] = u
        return u
      end
      if with_fb and ut == "EffectUnit" then
        local vals = v or {}
        local u = make_unit(ut, vals, nil, true)
        u.Visible = vals.Visible ~= false
        u.restart_calls = 0
        function u:SetPosition(p) self.Position = p end
        function u:SetScale(sc) self.Scale = sc end
        function u:SetVisible(vis) self.Visible = vis == true end
        function u:Restart() self.restart_calls = self.restart_calls + 1 end
        state.effect_units[#state.effect_units + 1] = u
        return u
      end
      if type(ut) ~= "string" or ut:sub(1, 3) ~= "EUI" then return nil end
      return make_eui_node(state, ut, v or {}, false)
    end,
  }
  return state, install_globals(ctors, function()
    fake.services.World = nil
    fake.services.SceneGui = nil
    fake.services.StarterGui = nil
    fake.services.UserInputService = nil
    if with_fb then fake.services.SoundService = nil end
  end)
end

return FakeWorld
