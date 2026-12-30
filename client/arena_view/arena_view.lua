-- 会话型战场深视图：统一投影、相机、外观解析与两条独立渲染流，宿主仅注入渲染工厂。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local VC = require("client.arena_view.visual_config")
local Projection = require("client.arena_view.projection")
local EffectsModel = require("client.arena_view.effects_model")
local FeedbackRouter = require("client.arena_view.feedback_router")

local Config, freeze = Kernel.Config, Kernel.freeze
local EntityModel, VisualModel = EffectsModel.EntityModel, EffectsModel.VisualModel
local FALLBACK_SHAPE, FB_COLOR, EMPTY = "sphere", VC.FALLBACK_COLOR, {}
local RO_PREFIX = "视觉反馈只读视图，禁止修改字段: "

local function valid_resource(value)
  return type(value) == "string" and value ~= "" and value or nil
end

local function copy_color(color, fallback)
  local src = type(color) == "table" and color or fallback
  return freeze({ r = src.r, g = src.g, b = src.b }, RO_PREFIX, true)
end

local function pick_section(config, l, u, fb)
  local v = fb
  if config ~= nil and config[l] ~= nil then v = config[l] end
  if config ~= nil and config[l] == nil and config[u] ~= nil then v = config[u] end
  return type(v) == "table" and v or EMPTY
end

local function destroy_handle(handles, key, slot)
  local ok, destroyed = pcall(slot.handle.destroy, slot.handle)
  if ok and destroyed ~= false then
    handles[key] = nil
    return true
  end
  return false
end

---@alias AppA { _colors: table<integer, table>, _fallback_color: table, _shapes: table<string, table>, _cache: table }
---@alias AppB { _models: table<string, string>, _effects: table<string, string>, _audio: table<string, string> }
---@class ClientVisualAppearance: AppA, AppB
---@field _icons table<string, string>
local Appearance = {}
Appearance.__index = Appearance

function Appearance.new(cfg)
  local p, colors = pick_section, {}
  local palette = p(cfg, "palette", "PALETTE", VC.PALETTE)
  for i = 1, #palette do
    local e = palette[i]
    if e ~= nil and e.index ~= nil and type(e.rgb) == "table" then colors[e.index] = copy_color(e.rgb, FB_COLOR) end
  end
  return setmetatable({
    _colors = colors, _fallback_color = copy_color(FB_COLOR, FB_COLOR), _cache = {},
    _shapes = p(cfg, "shapes", "SHAPES", VC.SHAPES), _models = p(cfg, "models", "MODELS", VC.MODELS),
    _effects = p(cfg, "effects", "EFFECTS", VC.EFFECTS), _audio = p(cfg, "audio", "AUDIO", VC.AUDIO),
    _icons = p(cfg, "icons", "ICONS", VC.ICONS),
  }, Appearance)
end

function Appearance:color(color_index)
  return self._colors[color_index] or self._fallback_color
end

function Appearance:resolve(key)
  local app_key = key == "DisguiseMine" and Config.SKILLS.DisguiseMine.DISGUISE_AS or key
  local cached = self._cache[app_key]
  if cached ~= nil then return cached end
  local def = VC.APPEARANCE[app_key] or EMPTY
  local shape = def.shape or FALLBACK_SHAPE
  local se, fs = self._shapes[shape], VC.SHAPES[FALLBACK_SHAPE]
  local placeholder = valid_resource(se and se.mesh) or valid_resource(fs and fs.mesh) or ""
  local model_id, d = valid_resource(self._models[app_key]), def.diameter_m or 1
  local resolved = freeze({
    appearance_key = app_key, shape = shape, model_id = model_id,
    mesh_id = model_id or placeholder, fallback_mesh_id = placeholder, using_fallback = model_id == nil,
    effect_id = valid_resource(self._effects[app_key]), audio_id = valid_resource(self._audio[app_key]),
    icon_id = valid_resource(self._icons[app_key]) or VC.FALLBACK_ICON,
    color = copy_color(def.color, FB_COLOR), alpha = def.alpha or 1,
    tint_color = def.tint_color == true, material_key = def.material_key or "solid", skin_mode = "default",
    diameter_m = d, center_height_m = def.center_height_m or d / 2, ground_m = def.ground_m or 0,
  }, RO_PREFIX, true)
  self._cache[app_key] = resolved
  return resolved
end

---@class ClientVisualRenderer: { _factory: table, _handles: table<integer, table>, _generation: integer }
local Renderer = {}
Renderer.__index = Renderer

function Renderer.new(factory)
  if type(factory) ~= "table" or type(factory.create) ~= "function" then
    error("Visual Renderer.new 需要实现 create(descriptor) 的渲染工厂", 2)
  end
  return setmetatable({ _factory = factory, _handles = {}, _generation = 0 }, Renderer)
end

function Renderer:sync(descriptors, structure_only)
  self._generation = self._generation + 1
  local gen, handles = self._generation, self._handles
  local n = type(descriptors) == "table" and #descriptors or 0
  local has_new = false
  -- 1) 先标记继续存活的实体；structure_only 时跳过已存在实体的冗余位姿更新（交由同帧 advance 统一刷新）。
  for i = 1, n do
    local d = descriptors[i]
    local slot = handles[d.id]
    if slot ~= nil then
      slot.generation = gen
      if not structure_only then slot.handle:update(d) end
    else
      has_new = true
    end
  end
  -- 2) 先把离开视野的旧实体回收到对象池，再为新实体借池创建，避免切视野/重生时误触发大批量 pool_miss。
  local key = next(handles)
  while key ~= nil do
    local next_key, slot = next(handles, key), handles[key]
    if slot.generation ~= gen then destroy_handle(handles, key, slot) end
    key = next_key
  end
  if not has_new then return end
  -- 3) 从已回收的池中创建新实体句柄。
  for i = 1, n do
    local d = descriptors[i]
    if handles[d.id] == nil then
      local handle = self._factory:create(d)
      if handle ~= nil then handles[d.id] = { handle = handle, generation = gen } end
    end
  end
end

function Renderer:dispose()
  local handles, all_destroyed = self._handles, true
  for key, slot in pairs(handles) do
    if not destroy_handle(handles, key, slot) then all_destroyed = false end
  end
  return all_destroyed
end

local function sync_streams(self, sync_visual, sync_entity, structure_only)
  if sync_visual and self._visual_renderer ~= nil then
    pcall(self._visual_renderer.sync, self._visual_renderer, self._visual_model:descriptors(), structure_only)
  end
  if sync_entity and self._entity_renderer ~= nil then
    pcall(self._entity_renderer.sync, self._entity_renderer, self._entity_model:sync(self._projection:view()), structure_only)
  end
end

local function handle_message(self, message, validate, defer_render, structure_only)
  if type(message) == "table" and message.type == Protocol.MESSAGE_TYPES.EVENT then
    local events = message.events
    if validate then
      local normalized, err = Protocol.validate_message(message)
      if normalized == nil then return false, err end
      events = normalized.events
    end
    local view = self._projection:view()
    local local_eid = view.local_entity_id
    local cam = view.camera
    local entity_dirty, proj_dirty = false, false
    for i = 1, #events do
      local e = events[i]
      if type(e) == "table" then
        local et = e.event_type
        if et == Protocol.EVENT_TYPES.PICKUP then
          if self._projection:mark_pickup_consumed(e.pickup_id, e.tick, true) then
            entity_dirty, proj_dirty = true, true
          end
          if e.entity_id == local_eid and e.pickup_kind ~= nil and Config.SKILLS[e.pickup_kind] ~= nil then
            if self._projection:note_local_pickup_skill(e.entity_id, e.pickup_kind, e.tick, true) then
              proj_dirty = true
            end
          end
        elseif et == Protocol.EVENT_TYPES.SKILL_CAST and e.entity_id == local_eid then
          self._projection:note_local_skill_cast(e.entity_id)
        elseif et == Protocol.EVENT_TYPES.DEATH and e.entity_id == local_eid then
          self._projection:record_local_death(e.cause, e.killer_id, e.x_m, e.y_m, e.tick)
        end
      end
    end
    if proj_dirty then self._projection:advance(0) end
    self._feedback:route_events(events, local_eid, cam.x_m, cam.y_m, self._on_local_pickup)
    self._visual_model:apply_events(events)
    if defer_render then
      self._visual_sync_pending = true
    else
      sync_streams(self, true, entity_dirty, structure_only)
    end
    return false
  end
  local recv = validate and self._projection.receive_message or self._projection.receive_normalized_message
  local accepted, err, normalized = recv(self._projection, message)
  if not accepted then return false, err end
  self._visual_model:apply_snapshot(normalized)
  if defer_render then
    self._visual_sync_pending = true
  else
    sync_streams(self, true, true, structure_only)
    if structure_only then self._visual_sync_pending = true end
  end
  return true
end

local function dispose_renderer(renderer)
  if renderer == nil then return nil, true end
  local ok, disposed = pcall(renderer.dispose, renderer)
  if ok and disposed then return nil, true end
  return renderer, false
end

---@alias VCore { _projection: ClientArenaProjection, _entity_model: ClientEntityModel, _factory: table? }
---@alias VRend { _visual_model: ClientVisualModel, _entity_renderer: ClientVisualRenderer?, _disposed: boolean }
---@class ClientArenaView: VCore, VRend
---@field _visual_renderer ClientVisualRenderer?
---@field _visual_sync_pending boolean
---@field _feedback ClientFeedbackRouter
---@field _on_local_pickup fun(entity_id: integer, strength: number)
local ArenaView = {}
ArenaView.__index = ArenaView
ArenaView.resolve_death_hold_s = FeedbackRouter.resolve_death_hold_s
ArenaView.DEATH_HOLD_NORMAL_S = FeedbackRouter.DEATH_HOLD_NORMAL_S

---@param options table?
---@return ClientArenaView?, string?
function ArenaView.new(options)
  options = options or {}
  local app = Appearance.new(options.config)
  local proj = Projection.new(options)
  local entity_model = EntityModel.new({ appearance = app, skill_specs = options.skill_specs })
  local feedback = FeedbackRouter.new(app)
  local visual_model = VisualModel.new({
    appearance = app,
    on_ink_explosion = function(x_m, y_m)
      ---@type any
      local cam = proj:view().camera
      local cx = cam ~= nil and cam.x_m or 0
      local cy = cam ~= nil and cam.y_m or 0
      feedback:on_ink_explosion(x_m, y_m, cx, cy)
    end,
  })
  local self = setmetatable({
    _projection = proj, _entity_model = entity_model,
    _visual_model = visual_model, _feedback = feedback, _disposed = false, _visual_sync_pending = false,
    _on_local_pickup = function(eid, strength) entity_model:trigger_head_pulse(eid, strength) end,
  }, ArenaView)
  if options.factory ~= nil then
    local attached, err = self:attach_factory(options.factory)
    if not attached then return nil, err end
  end
  return self
end

---@param message table
---@return boolean, string?
function ArenaView:receive_message(message)
  return handle_message(self, message, true)
end

-- 内部调用约定：仅供 client.gate Channel:receive_wire 已解码归一化的消息复用；外部纯数据必须走 receive_message。
-- defer_render 为 true 时将 3D 渲染同步合批到批次末尾；structure_only 为 true 时仅同步实体增删，跳过已有实体的重复位姿更新。
---@param message table
---@param defer_render boolean?
---@param structure_only boolean?
---@return boolean, string?
function ArenaView:receive_channel_message(message, defer_render, structure_only)
  return handle_message(self, message, false, defer_render == true, structure_only == true)
end

---@param delta_seconds number
---@return table
function ArenaView:advance(delta_seconds)
  self._projection:advance(delta_seconds)
  self._entity_model:advance_pulses(delta_seconds)
  local view = self._projection:view()
  self._feedback:observe_frame(view, delta_seconds)
  local visual_dirty = self._visual_model:sync_snake_poses(view.snakes) or self._visual_sync_pending
  self._visual_sync_pending = false
  sync_streams(self, visual_dirty, true)
  return view
end

-- 触发本地按键同帧即时起手反馈（<=16.7ms）：同时触发主角蛇头微脉冲与反馈指令。
---@param skill string?
function ArenaView:trigger_local_skill_anticipation(skill)
  local view = self._projection:view()
  local eid = view.local_entity_id
  ---@type any
  local cam = view.camera
  local cx = cam ~= nil and cam.x_m or 0
  local cy = cam ~= nil and cam.y_m or 0
  if eid ~= nil then self._entity_model:trigger_head_pulse(eid, 0.26) end
  self._feedback:trigger_local_skill_anticipation(skill, cx, cy)
end

-- 取走自上次调用以来累积的视听/相机/HUD 反馈指令（复用内部缓冲，零热路径分配）。
---@return table[], integer
function ArenaView:drain_feedback_cues()
  local out, count = self._feedback:drain_into()
  return out, count
end

---@return table
function ArenaView:view()
  return self._projection:view()
end

---@param account_id string?
function ArenaView:set_local_account_id(account_id)
  self._projection:set_local_account_id(account_id)
end

---@param dx number
---@param dy number
function ArenaView:set_local_desired_direction(dx, dy)
  self._projection:set_local_desired_direction(dx, dy)
end

---@param seq integer
---@param dx number
---@param dy number
function ArenaView:record_local_input(seq, dx, dy)
  self._projection:record_local_input(seq, dx, dy)
end

---@return table
function ArenaView:prediction_stats()
  return self._projection:prediction_stats()
end

---@param factory table
---@return boolean, string?
function ArenaView:attach_factory(factory)
  if type(factory) ~= "table" or type(factory.create) ~= "function" then return false, "invalid_visual_factory" end
  if self._disposed then return false, "disposed" end
  if self._factory ~= nil and self._factory ~= factory then return false, "factory_already_attached" end
  if self._factory == nil then
    self._entity_renderer, self._visual_renderer, self._factory = Renderer.new(factory), Renderer.new(factory), factory
  end
  sync_streams(self, true, true)
  return true
end

---@return boolean, string?
function ArenaView:dispose()
  if self._disposed and self._entity_renderer == nil and self._visual_renderer == nil and self._factory == nil then
    return true
  end
  self._disposed = true
  local fac = self._factory
  if fac ~= nil then fac._disposing = true end
  local entity_ok, visual_ok
  self._entity_renderer, entity_ok = dispose_renderer(self._entity_renderer)
  self._visual_renderer, visual_ok = dispose_renderer(self._visual_renderer)
  local pool_ok, pool_err = true, nil
  if fac ~= nil and type(fac.dispose) == "function" then
    local ok, done, err = pcall(fac.dispose, fac)
    pool_ok = ok and done ~= false
    if not pool_ok then
      if not ok then pool_err = tostring(done)
      elseif type(err) == "string" and #err > 0 then pool_err = err
      elseif type(done) == "string" and #done > 0 then pool_err = done
      else pool_err = "render_dispose_failed" end
    end
  end
  if not entity_ok or not visual_ok or not pool_ok then return false, pool_err or "render_dispose_failed" end
  self._factory = nil
  return true
end

return ArenaView
