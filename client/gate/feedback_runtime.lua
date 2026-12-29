-- 客户端视听与相机冲击宿主运行时：唯一触碰 SE 引擎 EffectUnit 与 SoundService 的反馈模块。
-- 实机约束（2026-12 SE 10.0.404）：
--   1. 单帧直建 24 个 EffectUnit 耗时 238.7 ms，必须按 effect_id 分桶池化并以 SetPosition+SetScale+Restart 复用（16.7 ms）。
--   2. 单帧无节流堆 32 路音效耗时 61.3 ms，必须限制 250ms 窗 <= 4 路（L0 豁免至 6 路）且单帧 <= 2 路。
--   3. 预分配复用 Vector3 与活跃槽位，稳态零热路径表/向量分配。
---@class ClientFeedbackEffectSlot
---@field unit table
---@field effect_id string
---@field pos table
---@field scale table
---@field expires_s number

---@class ClientFeedbackStats
---@field effect_creates integer
---@field effect_restarts integer
---@field effect_destroys integer
---@field effect_active_peak integer
---@field effect_dropped integer
---@field audio_2d integer
---@field audio_3d integer
---@field audio_throttled integer
---@field shake_triggers integer

---@class ClientFeedbackRuntime
---@field _world table?
---@field _sound table?
---@field _meters_to_units number
---@field _pool_cap integer
---@field _max_active integer
---@field _pool table<string, ClientFeedbackEffectSlot[]>
---@field _pool_count integer
---@field _active ClientFeedbackEffectSlot[]
---@field _clock_s number
---@field _audio_win_reset_s number
---@field _audio_win_count integer
---@field _audio_frame_count integer
---@field _audio_last_by_id table<string, number>
---@field _audio_pos_vec table?
---@field _shake_amp number
---@field _shake_rem_s number
---@field _shake_dur_s number
---@field _shake_x number
---@field _shake_z number
---@field _stats ClientFeedbackStats
---@field _disposed boolean
local FeedbackRuntime = {}
FeedbackRuntime.__index = FeedbackRuntime

local DEFAULT_POOL_CAPACITY = 48
local DEFAULT_MAX_ACTIVE = 32
local AUDIO_WINDOW_S = 0.25
local AUDIO_WINDOW_LIMIT_NORMAL = 4
local AUDIO_WINDOW_LIMIT_L0 = 6
local AUDIO_FRAME_LIMIT = 2
local AUDIO_SAME_KEY_COOLDOWN_S = 0.075
local SHAKE_FREQ_X = 67.0
local SHAKE_FREQ_Z = 53.0

local function is_finite(v) return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge end

local function get_service(name)
  local g = _G.game
  if g == nil or type(g.GetService) ~= "function" then return nil end
  local ok, svc = pcall(g.GetService, g, name)
  return ok and svc or nil
end

local function resolve_world()
  local w = _G.World
  if w ~= nil and type(w.CreateUnit) == "function" then return w end
  local svc = get_service("World")
  return (svc ~= nil and type(svc.CreateUnit) == "function") and svc or nil
end

---@return any
local function new_vec3(x, y, z)
  local v3 = _G.Vector3
  if v3 == nil or type(v3.New) ~= "function" then return nil end
  local ok, v = pcall(v3.New, x, y, z)
  if ok then return v end
  return nil
end

---@type any
local probed_v3_new = nil
---@type boolean
local v3_writable = false
---@param v any
local function probe_v3_write(v)
  v.x = 1
end

local function write_vec3(vec, x, y, z)
  local v3 = _G.Vector3
  if v3 == nil or type(v3.New) ~= "function" then return nil end
  if probed_v3_new ~= v3.New then
    probed_v3_new = v3.New
    v3_writable = false
    local p = new_vec3(0, 0, 0)
    if p ~= nil and pcall(probe_v3_write, p) and p.x == 1 then
      v3_writable = true
    end
  end
  if v3_writable and vec ~= nil then
    vec.x, vec.y, vec.z = x, y, z
    return vec
  end
  return new_vec3(x, y, z)
end

local function destroy_unit(u)
  if u == nil or type(u.Destroy) ~= "function" then return end
  pcall(u.Destroy, u)
end

local function set_effect_visible(u, vis)
  if u == nil then return end
  if type(u.SetVisible) == "function" then
    pcall(u.SetVisible, u, vis)
  else
    pcall(function() u.Visible = vis end)
  end
end

---@param options table?
---@return ClientFeedbackRuntime
function FeedbackRuntime.new(options)
  options = type(options) == "table" and options or {}
  return setmetatable({
    _world = options.world or resolve_world(),
    _sound = options.sound or get_service("SoundService"),
    _meters_to_units = (type(options.meters_to_units) == "number" and options.meters_to_units > 0)
      and options.meters_to_units or 1,
    _pool_cap = options.pool_capacity or DEFAULT_POOL_CAPACITY,
    _max_active = options.max_active or DEFAULT_MAX_ACTIVE,
    _pool = {}, -- 按特效编号分桶缓存空闲槽位
    _pool_count = 0,
    _active = {}, -- 当前播放中的活跃槽位数组
    _clock_s = 0.0,
    -- 音频限流状态
    _audio_win_reset_s = 0.0,
    _audio_win_count = 0,
    _audio_frame_count = 0,
    _audio_last_by_id = {},
    _audio_pos_vec = new_vec3(0, 0, 0),
    -- 相机震动衰减状态（标量零分配）
    _shake_amp = 0.0,
    _shake_rem_s = 0.0,
    _shake_dur_s = 0.0,
    _shake_x = 0.0,
    _shake_z = 0.0,
    -- 观测计数（供离线单测与性能验收读取）
    _stats = {
      effect_creates = 0, effect_restarts = 0, effect_destroys = 0,
      effect_active_peak = 0, effect_dropped = 0,
      audio_2d = 0, audio_3d = 0, audio_throttled = 0,
      shake_triggers = 0,
    },
    _disposed = false,
  }, FeedbackRuntime)
end

function FeedbackRuntime:_acquire_effect(effect_id, x_m, y_m, scale, dur_s, is_l0)
  if self._disposed or type(effect_id) ~= "string" or effect_id == "" then return false end
  local world = self._world
  if world == nil or type(world.CreateUnit) ~= "function" then return false end
  local active = self._active
  local slot = nil

  -- 超出并发活跃上限时仅 L0 主角可抢占最早活跃槽位，非主角直接降噪丢弃。
  if #active >= self._max_active then
    if not is_l0 then
      self._stats.effect_dropped = self._stats.effect_dropped + 1
      return false
    end
    ---@type integer?
    local idx = nil
    for i = 1, #active do
      if active[i].effect_id == effect_id then idx = i; break end
    end
    if idx ~= nil then
      slot = table.remove(active, idx)
    else
      self._stats.effect_dropped = self._stats.effect_dropped + 1
      return false
    end
  end

  local us = self._meters_to_units
  local px, py, pz = (x_m or 0) * us, 0.35 * us, (y_m or 0) * us
  local sc = (scale or 1) * us

  if slot == nil then
    local bucket = self._pool[effect_id]
    if bucket ~= nil and #bucket > 0 then
      slot = bucket[#bucket]
      bucket[#bucket] = nil
      self._pool_count = self._pool_count - 1
    end
  end

  if slot ~= nil then
    local u = slot.unit
    local pos = write_vec3(slot.pos, px, py, pz)
    local sv = write_vec3(slot.scale, sc, sc, sc)
    if pos ~= nil then
      slot.pos = pos
      if type(u.SetPosition) == "function" then pcall(u.SetPosition, u, pos) else pcall(function() u.Position = pos end) end
    end
    if sv ~= nil then
      slot.scale = sv
      if type(u.SetScale) == "function" then pcall(u.SetScale, u, sv) else pcall(function() u.Scale = sv end) end
    end
    set_effect_visible(u, true)
    if type(u.Restart) == "function" then pcall(u.Restart, u) end
    slot.expires_s = self._clock_s + (dur_s or 0.35)
    active[#active + 1] = slot
    self._stats.effect_restarts = self._stats.effect_restarts + 1
  else
    local pos, sv = new_vec3(px, py, pz), new_vec3(sc, sc, sc)
    if pos == nil or sv == nil then return false end
    local ok, u = pcall(world.CreateUnit, world, "EffectUnit", {
      EffectId = effect_id, Position = pos, Scale = sv,
      Visible = true, Volume = 0, IsMute = true,
    })
    if not ok or u == nil then return false end
    slot = { unit = u, effect_id = effect_id, pos = pos, scale = sv, expires_s = self._clock_s + (dur_s or 0.35) }
    active[#active + 1] = slot
    self._stats.effect_creates = self._stats.effect_creates + 1
  end

  if #active > self._stats.effect_active_peak then self._stats.effect_active_peak = #active end
  return true
end

function FeedbackRuntime:_play_audio(audio_id, is_2d, x_m, y_m, volume, pitch, is_l0)
  if self._disposed or type(audio_id) ~= "string" or audio_id == "" then return false end
  local sound = self._sound
  if sound == nil then return false end
  local now = self._clock_s
  if now >= self._audio_win_reset_s then
    self._audio_win_reset_s = now + AUDIO_WINDOW_S
    self._audio_win_count = 0
  end
  local win_limit = is_l0 and AUDIO_WINDOW_LIMIT_L0 or AUDIO_WINDOW_LIMIT_NORMAL
  if self._audio_frame_count >= AUDIO_FRAME_LIMIT or self._audio_win_count >= win_limit then
    self._stats.audio_throttled = self._stats.audio_throttled + 1
    return false
  end
  local last_s = self._audio_last_by_id[audio_id]
  if last_s ~= nil and (now - last_s) < AUDIO_SAME_KEY_COOLDOWN_S then
    self._stats.audio_throttled = self._stats.audio_throttled + 1
    return false
  end

  local vol, spd = volume or 80, pitch or 1.0
  local ok = false
  if is_2d then
    if type(sound.PlayLocalSound) == "function" then
      ok = pcall(sound.PlayLocalSound, sound, audio_id, vol, spd) == true
    elseif type(sound.Play2D) == "function" then
      ok = pcall(sound.Play2D, sound, audio_id, vol, spd, false, false, 1.2) == true
    end
    if ok then self._stats.audio_2d = self._stats.audio_2d + 1 end
  else
    if type(sound.Play3D) == "function" then
      local us = self._meters_to_units
      local pos = write_vec3(self._audio_pos_vec, (x_m or 0) * us, 0.5 * us, (y_m or 0) * us)
      if pos ~= nil then
        self._audio_pos_vec = pos
        ok = pcall(sound.Play3D, sound, audio_id, pos, 1.2, vol, spd, false) == true
      end
    end
    if ok then self._stats.audio_3d = self._stats.audio_3d + 1 end
  end
  if ok then
    self._audio_last_by_id[audio_id] = now
    self._audio_win_count = self._audio_win_count + 1
    self._audio_frame_count = self._audio_frame_count + 1
  end
  return ok
end

function FeedbackRuntime:_trigger_shake(intensity, duration_s)
  if type(intensity) ~= "number" or intensity <= 0 then return end
  local dur = (type(duration_s) == "number" and duration_s > 0) and duration_s or 0.14
  if intensity >= self._shake_amp or self._shake_rem_s <= 0 then
    self._shake_amp = intensity
    self._shake_dur_s = dur
    self._shake_rem_s = dur
  else
    self._shake_rem_s = math.max(self._shake_rem_s, dur * 0.5)
  end
  self._stats.shake_triggers = self._stats.shake_triggers + 1
end

---@param cues table[]
---@param count integer
---@param on_ui_cue (fun(cue: table))?
function FeedbackRuntime:consume_cues(cues, count, on_ui_cue)
  if self._disposed or type(cues) ~= "table" or (count or 0) <= 0 then return end
  for i = 1, count do
    local c = cues[i]
    if c ~= nil then
      local ct = c.cue_type
      local is_l0 = c.tier == 0
      if ct == "effect" then
        self:_acquire_effect(c.effect_id, c.x_m, c.y_m, c.scale, c.duration_s, is_l0)
      elseif ct == "audio" then
        self:_play_audio(c.audio_id, c.is_2d, c.x_m, c.y_m, c.volume, c.pitch, is_l0)
      elseif ct == "camera_shake" then
        self:_trigger_shake(c.shake_intensity, c.shake_duration_s)
      elseif ct == "skill_anticipation" then
        self:_play_audio(c.audio_id, true, c.x_m, c.y_m, c.volume, c.pitch, true)
      elseif on_ui_cue ~= nil and (ct == "hud_pulse" or ct == "kill_banner" or ct == "death_hold") then
        on_ui_cue(c)
      end
    end
  end
end

function FeedbackRuntime:advance(dt)
  if self._disposed then return end
  self._audio_frame_count = 0
  if is_finite(dt) and dt > 0 then
    self._clock_s = self._clock_s + dt
    if self._shake_rem_s > 0 then
      self._shake_rem_s = math.max(0, self._shake_rem_s - dt)
      if self._shake_rem_s <= 0 then
        self._shake_amp, self._shake_x, self._shake_z = 0, 0, 0
      else
        local ratio = self._shake_dur_s > 0 and (self._shake_rem_s / self._shake_dur_s) or 0
        local amp = self._shake_amp * ratio * self._meters_to_units
        self._shake_x = math.sin(self._clock_s * SHAKE_FREQ_X) * amp
        self._shake_z = math.cos(self._clock_s * SHAKE_FREQ_Z) * amp
      end
    end
  end
  local active, write = self._active, 0
  local now = self._clock_s
  for i = 1, #active do
    local slot = active[i]
    if slot.expires_s <= now then
      set_effect_visible(slot.unit, false)
      if self._pool_count < self._pool_cap then
        local b = self._pool[slot.effect_id]
        if b == nil then b = {}; self._pool[slot.effect_id] = b end
        b[#b + 1] = slot
        self._pool_count = self._pool_count + 1
      else
        destroy_unit(slot.unit)
        self._stats.effect_destroys = self._stats.effect_destroys + 1
      end
    else
      write = write + 1
      active[write] = slot
    end
  end
  for i = write + 1, #active do active[i] = nil end
end

---@return number, number
function FeedbackRuntime:camera_shake_offset()
  return self._shake_x, self._shake_z
end

function FeedbackRuntime:stats()
  return self._stats
end

function FeedbackRuntime:dispose()
  if self._disposed then return true end
  self._disposed = true
  self._shake_amp, self._shake_rem_s, self._shake_x, self._shake_z = 0, 0, 0, 0
  for i = 1, #self._active do
    destroy_unit(self._active[i].unit)
    self._stats.effect_destroys = self._stats.effect_destroys + 1
    self._active[i] = nil
  end
  for key, list in pairs(self._pool) do
    for i = 1, #list do
      destroy_unit(list[i].unit)
      self._stats.effect_destroys = self._stats.effect_destroys + 1
    end
    self._pool[key] = nil
  end
  self._pool_count = 0
  return true
end

return FeedbackRuntime
