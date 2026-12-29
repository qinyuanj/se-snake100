-- 客户端纯数据事件反馈路由器：零引擎依赖、预分配槽位零热路径分配。
-- 统一消费全部 12 种协议事件与本地瞬时状态边沿，按 L0 主角 / L1 近场(<=22m) / L2 中远端(<=50m) / L3 丢弃分层输出。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

local Config = Kernel.Config
local ET, SKILLS = Protocol.EVENT_TYPES, Protocol.SKILLS
local L1_RADIUS_SQ = 22 * 22
local L2_RADIUS_SQ = 50 * 50
local MAX_CUES = 64
local SHIELD_WARN_TICKS = 24 -- 0.8s 破盾前兆音触发拍数
local DANGER_WARN_COOLDOWN_S = 0.60
local EAT_STREAK_WINDOW_S = 1.20
local DEATH_HOLD_NORMAL_S = 0.35
local DEATH_HOLD_SHORT_S = 0.20
local DEATH_HOLD_SHORT_THRESHOLD_TICKS = 45 -- <= 1.5s 复活等待时自动缩短定格

-- 全部 10 种技能的施放视听配置表（轻快派对感，单一表驱动零分支遗漏）。
local SKILL_CAST_FEEDBACK = {
  [SKILLS.INK_BOMB] = { fx = "InkBombWarning", audio = "SkillTrigger", dur = 0.60, scale = 0.55, shake = 0.14, shake_dur = 0.12, l2 = true },
  [SKILLS.FIRE_RING] = { fx = "FireRing", audio = "FireRing", dur = 0.35, scale = 1.4, shake = 0.32, shake_dur = 0.18, l2 = true },
  [SKILLS.MUD_SWAMP] = { fx = "MudSwampLanding", audio = "MudSwampLanding", dur = 0.45, scale = 1.6, shake = 0.16, shake_dur = 0.14, l2 = true },
  [SKILLS.AUTO_TURRET] = { fx = "AutoTurret", audio = "AutoTurretAttack", dur = 0.50, scale = 1.2, shake = 0.12, shake_dur = 0.10, l2 = false },
  [SKILLS.SCALPEL] = { fx = "ScalpelSlash", audio = "ScalpelSlash", dur = 0.32, scale = 1.3, shake = 0.24, shake_dur = 0.14, l2 = false },
  [SKILLS.GOLDEN_BELL] = { fx = "ShieldSpawn", audio = "GoldenBellShield", dur = 0.45, scale = 1.2, shake = 0.15, shake_dur = 0.12, l2 = false },
  [SKILLS.SPEED_BOOTS] = { fx = "SpeedBoots", audio = "SpeedBoots", dur = 0.45, scale = 1.0, shake = 0.10, shake_dur = 0.10, l2 = false },
  [SKILLS.GIANTIZE] = { fx = "Giantize", audio = "Giantize", dur = 0.50, scale = 1.4, shake = 0.22, shake_dur = 0.16, l2 = false },
  [SKILLS.VACUUM] = { fx = "Vacuum", audio = "Vacuum", dur = 0.45, scale = 1.2, shake = 0.10, shake_dur = 0.10, l2 = false },
  [SKILLS.DISGUISE_MINE] = { fx = "DisguiseMine", audio = "DisguiseMine", dur = 0.30, scale = 0.8, shake = 0.0, shake_dur = 0.0, l2 = false },
}

-- 全部攻击/陷阱类 skill_hit 视听配置表（覆盖 AutoTurret / Scalpel / DisguiseMine 及 MudSwamp）。
local SKILL_HIT_FEEDBACK = {
  [SKILLS.AUTO_TURRET] = { fx = "HitImpact", audio = "AutoTurretAttack", dur = 0.25, scale = 0.9, shake = 0.16, shake_dur = 0.12 },
  [SKILLS.SCALPEL] = { fx = "HitImpact", audio = "ScalpelSlash", dur = 0.30, scale = 1.2, shake = 0.28, shake_dur = 0.16 },
  [SKILLS.DISGUISE_MINE] = { fx = "DisguiseMine", audio = "DisguiseMine", dur = 0.45, scale = 1.5, shake = 0.38, shake_dur = 0.22 },
  [SKILLS.MUD_SWAMP] = { fx = "MudSwampPool", audio = "MudSwamp", dur = 0.35, scale = 1.0, shake = 0.14, shake_dur = 0.12 },
}

local function new_cue_slot()
  return {
    cue_type = "", tier = 0, event_type = "", skill = nil, cause = nil, pickup_kind = nil,
    effect_id = nil, audio_id = nil, x_m = 0, y_m = 0, scale = 1, duration_s = 0,
    is_2d = false, volume = 80, pitch = 1, shake_intensity = 0, shake_duration_s = 0,
    kill_streak = 0, pulse_target = nil, hold_s = 0,
  }
end

local function reset_slot(s)
  s.cue_type, s.tier, s.event_type = "", 0, ""
  s.skill, s.cause, s.pickup_kind = nil, nil, nil
  s.effect_id, s.audio_id = nil, nil
  s.x_m, s.y_m, s.scale, s.duration_s = 0, 0, 1, 0
  s.is_2d, s.volume, s.pitch = false, 80, 1
  s.shake_intensity, s.shake_duration_s = 0, 0
  s.kill_streak, s.pulse_target, s.hold_s = 0, nil, 0
end

local function sq_dist(ax, ay, bx, by)
  local dx, dy = ax - bx, ay - by
  return dx * dx + dy * dy
end

---@class ClientFeedbackRouter
---@field _effects table<string, string>
---@field _audio table<string, string>
---@field _slots table[]
---@field _count integer
---@field _out table[]
---@field _clock_s number
---@field _eat_streak integer
---@field _last_eat_s number
---@field _kill_streak integer
---@field _last_drop_tick integer
---@field _last_danger_warn_s number
---@field _prev_danger boolean
---@field _prev_prot_ticks integer
---@field _prev_bell_ticks integer
---@field _last_local_eid integer?
local FeedbackRouter = {}
FeedbackRouter.__index = FeedbackRouter

---@param appearance table
---@return ClientFeedbackRouter
function FeedbackRouter.new(appearance)
  local slots = {}
  for i = 1, MAX_CUES do slots[i] = new_cue_slot() end
  return setmetatable({
    _effects = appearance ~= nil and appearance._effects or {},
    _audio = appearance ~= nil and appearance._audio or {},
    _slots = slots,
    _count = 0,
    _out = {},
    _clock_s = 0,
    _eat_streak = 0,
    _last_eat_s = -10,
    _kill_streak = 0,
    _last_drop_tick = -1,
    _last_danger_warn_s = -10,
    _prev_danger = false,
    _prev_prot_ticks = 0,
    _prev_bell_ticks = 0,
    _last_local_eid = nil,
  }, FeedbackRouter)
end

function FeedbackRouter:_push()
  if self._count >= MAX_CUES then return nil end
  self._count = self._count + 1
  local slot = self._slots[self._count]
  reset_slot(slot)
  return slot
end

function FeedbackRouter:_fx(key) return key ~= nil and self._effects[key] or nil end
function FeedbackRouter:_au(key) return key ~= nil and self._audio[key] or nil end

function FeedbackRouter:_emit_fx(tier, etype, fx_key, x_m, y_m, scale, dur_s, skill, cause)
  local fid = self:_fx(fx_key)
  if fid == nil then return end
  local s = self:_push()
  if s == nil then return end
  s.cue_type, s.tier, s.event_type = "effect", tier, etype
  s.effect_id, s.x_m, s.y_m, s.scale, s.duration_s = fid, x_m or 0, y_m or 0, scale or 1, dur_s or 0.35
  s.skill, s.cause = skill, cause
end

function FeedbackRouter:_emit_audio(tier, etype, audio_key, is_2d, x_m, y_m, vol, pitch, skill, cause)
  local aid = self:_au(audio_key)
  if aid == nil then return end
  local s = self:_push()
  if s == nil then return end
  s.cue_type, s.tier, s.event_type = "audio", tier, etype
  s.audio_id, s.is_2d, s.x_m, s.y_m = aid, is_2d == true, x_m or 0, y_m or 0
  s.volume, s.pitch, s.skill, s.cause = vol or 80, pitch or 1.0, skill, cause
end

function FeedbackRouter:_emit_shake(etype, intensity, dur_s)
  if intensity == nil or intensity <= 0 then return end
  local s = self:_push()
  if s == nil then return end
  s.cue_type, s.tier, s.event_type = "camera_shake", 0, etype
  s.shake_intensity, s.shake_duration_s = intensity, dur_s or 0.14
end

function FeedbackRouter:_emit_hud_pulse(etype, target, pickup_kind)
  local s = self:_push()
  if s == nil then return end
  s.cue_type, s.tier, s.event_type = "hud_pulse", 0, etype
  s.pulse_target, s.pickup_kind = target, pickup_kind
end

local function classify_tier(is_l0, x_m, y_m, cam_x, cam_y)
  if is_l0 then return 0 end
  if x_m == nil or y_m == nil then return 3 end
  local d2 = sq_dist(x_m, y_m, cam_x, cam_y)
  if d2 <= L1_RADIUS_SQ then return 1 end
  if d2 <= L2_RADIUS_SQ then return 2 end
  return 3
end

---@param events table[]
---@param local_eid integer?
---@param cam_x number
---@param cam_y number
---@param on_local_pickup (fun(entity_id: integer, strength: number))?
function FeedbackRouter:route_events(events, local_eid, cam_x, cam_y, on_local_pickup)
  if type(events) ~= "table" then return end
  local cx, cy = cam_x or 0, cam_y or 0
  for i = 1, #events do
    local e = events[i]
    if type(e) == "table" then
      local et = e.event_type
      local is_l0 = local_eid ~= nil and (
        e.entity_id == local_eid or e.killer_id == local_eid or e.victim_id == local_eid
      )
      local ex, ey = e.x_m, e.y_m

      if et == ET.SPAWN or et == ET.REVIVE then
        if is_l0 and et == ET.REVIVE then self._kill_streak = 0 end
        local tier = classify_tier(is_l0, ex, ey, cx, cy)
        if tier <= 1 then
          self:_emit_fx(tier, et, "ShieldSpawn", ex, ey, 1.2, 0.45)
          self:_emit_fx(tier, et, "SpawnProtection", ex, ey, 1.0, 0.50)
          self:_emit_audio(tier, et, "GoldenBellShield", tier == 0, ex, ey, tier == 0 and 82 or 55, 1.0)
        end

      elseif et == ET.PICKUP then
        -- L0 主角拾取：全通道（连吃升调 2D 音效 + 轻粒子 + 蛇头弹性脉冲 + HUD 高亮脉冲）；非主角降噪忽略。
        if is_l0 then
          local pk = e.pickup_kind
          local is_food = pk ~= nil and Config.FOOD[pk] ~= nil
          local is_stat = pk ~= nil and Config.STAT_PICKUPS[pk] ~= nil
          local is_skill = pk ~= nil and Config.SKILLS[pk] ~= nil
          local strength = is_skill and 0.32 or (is_stat and 0.28 or 0.20)
          if on_local_pickup ~= nil then on_local_pickup(e.entity_id, strength) end
          self:_emit_fx(0, et, "PickupSpark", ex, ey, is_food and 0.7 or 1.0, 0.24)
          if is_food then
            if (self._clock_s - self._last_eat_s) <= EAT_STREAK_WINDOW_S then
              self._eat_streak = math.min(self._eat_streak + 1, 7)
            else
              self._eat_streak = 0
            end
            self._last_eat_s = self._clock_s
            local pitch = 1.0 + self._eat_streak * 0.04
            self:_emit_audio(0, et, "FoodPickup", true, ex, ey, 72, pitch)
            self:_emit_hud_pulse(et, "score", pk)
          elseif is_stat then
            self:_emit_audio(0, et, "StatPickup", true, ex, ey, 84, 1.06)
            local stat_attr = Config.STAT_PICKUPS[pk].ATTRIBUTE
            self:_emit_hud_pulse(et, stat_attr == "SPEED" and "speed" or (stat_attr == "SIZE" and "size" or "magnet"), pk)
          elseif is_skill then
            self:_emit_audio(0, et, "SkillPickup", true, ex, ey, 88, 1.0)
            self:_emit_hud_pulse(et, "skill", pk)
          end
        end

      elseif et == ET.SKILL_CAST then
        local spec = SKILL_CAST_FEEDBACK[e.skill]
        if spec ~= nil then
          local tx, ty = e.target_x_m or ex, e.target_y_m or ey
          local tier = classify_tier(is_l0, tx, ty, cx, cy)
          if tier == 0 or tier == 1 or (tier == 2 and spec.l2) then
            self:_emit_fx(tier, et, spec.fx, tx, ty, spec.scale, spec.dur, e.skill)
            if tier <= 1 then
              self:_emit_audio(tier, et, spec.audio, tier == 0, tx, ty, tier == 0 and 86 or 60, 1.0, e.skill)
            end
            if tier == 0 and spec.shake > 0 then
              self:_emit_shake(et, spec.shake, spec.shake_dur)
            end
          end
        end

      elseif et == ET.SKILL_HIT then
        local spec = SKILL_HIT_FEEDBACK[e.skill]
        if spec ~= nil then
          local tier = classify_tier(is_l0, ex, ey, cx, cy)
          if tier <= 1 then
            self:_emit_fx(tier, et, spec.fx, ex, ey, spec.scale, spec.dur, e.skill)
            if e.skill == SKILLS.DISGUISE_MINE then
              self:_emit_fx(tier, et, "DeathBurst", ex, ey, 1.2, 0.40, e.skill)
            end
            local is_victim = local_eid ~= nil and e.victim_id == local_eid
            local pitch = is_victim and 0.90 or 1.12
            self:_emit_audio(tier, et, spec.audio, tier == 0, ex, ey, tier == 0 and 90 or 62, pitch, e.skill)
            if tier == 0 then
              self:_emit_shake(et, is_victim and (spec.shake * 1.25) or spec.shake, spec.shake_dur)
            end
          end
        end

      elseif et == ET.SKILL_EXPIRE then
        local tier = classify_tier(is_l0, ex, ey, cx, cy)
        if tier == 0 then
          self:_emit_audio(0, et, "ShieldBreak", true, ex, ey, 50, 0.95, e.skill)
        end

      elseif et == ET.DEATH then
        local tier = classify_tier(is_l0, ex, ey, cx, cy)
        if tier <= 1 then
          self:_emit_fx(tier, et, "DeathBurst", ex, ey, tier == 0 and 1.4 or 1.1, 0.50, nil, e.cause)
          self:_emit_audio(tier, et, "Death", tier == 0, ex, ey, tier == 0 and 92 or 58, 1.0, nil, e.cause)
        end
        if is_l0 and e.entity_id == local_eid then
          self._kill_streak = 0
          self:_emit_shake(et, 0.45, 0.28)
          local s = self:_push()
          if s ~= nil then
            s.cue_type, s.tier, s.event_type = "death_hold", 0, et
            s.cause, s.x_m, s.y_m, s.hold_s = e.cause, ex or 0, ey or 0, DEATH_HOLD_NORMAL_S
          end
        end

      elseif et == ET.KILL then
        if local_eid ~= nil and e.killer_id == local_eid then
          self._kill_streak = self._kill_streak + 1
          self:_emit_audio(0, et, "Kill", true, cx, cy, 90, math.min(1.24, 1.0 + (self._kill_streak - 1) * 0.06), nil, e.cause)
          self:_emit_shake(et, 0.26, 0.16)
          local s = self:_push()
          if s ~= nil then
            s.cue_type, s.tier, s.event_type = "kill_banner", 0, et
            s.cause, s.kill_streak = e.cause, self._kill_streak
          end
        end

      elseif et == ET.DROP then
        -- 同拍近场爆出物去重（防阵亡一次掉 20 颗刷爆粒子与音效）
        if e.tick ~= self._last_drop_tick then
          local tier = classify_tier(is_l0, ex, ey, cx, cy)
          if tier <= 1 then
            self._last_drop_tick = e.tick or self._last_drop_tick
            self:_emit_fx(tier, et, "Food10Drop", ex, ey, 0.9, 0.30)
            self:_emit_audio(tier, et, "Food10Drop", tier == 0, ex, ey, 58, 1.0)
          end
        end

      elseif et == ET.PURCHASE_RESULT then
        if is_l0 then
          local key = e.ok == true and "SkillPickup" or "ShieldBreak"
          self:_emit_audio(0, et, key, true, cx, cy, 80, e.ok == true and 1.1 or 0.85)
        end
      end
      -- LEADERBOARD_DELTA（纯服务端榜单同步）与 GM_INJECT（开发面板直消费）不进入战场视听流。
    end
  end
end

-- 墨汁炸弹爆炸瞬态落地回调（爆炸为服务端瞬发且无独立 explosion 事件，由 VisualModel 落地瞬态触发）。
function FeedbackRouter:on_ink_explosion(x_m, y_m, cam_x, cam_y)
  local tier = classify_tier(false, x_m, y_m, cam_x or 0, cam_y or 0)
  if tier <= 1 then
    self:_emit_fx(tier, ET.SKILL_CAST, "InkBombExplosion", x_m, y_m, 1.4, 0.45, SKILLS.INK_BOMB)
    self:_emit_audio(tier, ET.SKILL_CAST, "InkBombExplosion", false, x_m, y_m, 88, 1.0, SKILLS.INK_BOMB)
    if sq_dist(x_m, y_m, cam_x or 0, cam_y or 0) <= 14 * 14 then
      self:_emit_shake(ET.SKILL_CAST, 0.30, 0.18)
    end
  end
end

-- 客户端按键同帧即时起手反馈（<=16.7ms）：无需等待 RTT 即刻给玩家操作确认。
function FeedbackRouter:trigger_local_skill_anticipation(skill, x_m, y_m)
  local s = self:_push()
  if s ~= nil then
    s.cue_type, s.tier, s.event_type = "skill_anticipation", 0, ET.SKILL_CAST
    s.skill, s.x_m, s.y_m = skill, x_m or 0, y_m or 0
    s.audio_id = self:_au("SkillTrigger")
    s.is_2d, s.volume, s.pitch = true, 68, 1.12
  end
end

-- 逐帧观察本地无敌盾临界/破盾边沿与 TTC 危险预警边沿（零表分配）。
function FeedbackRouter:observe_frame(view, dt)
  if type(dt) == "number" and dt > 0 then self._clock_s = self._clock_s + dt end
  if view == nil then return end
  local eid = view.local_entity_id
  ---@type table?
  local local_snake = nil
  if eid ~= nil and view.snakes ~= nil then
    for i = 1, #view.snakes do
      if view.snakes[i].entity_id == eid then local_snake = view.snakes[i]; break end
    end
  end
  if local_snake == nil then
    self._prev_prot_ticks, self._prev_bell_ticks, self._prev_danger = 0, 0, false
    return
  end
  local buffs = local_snake.buffs or {}
  local prot = buffs.protection_ticks or 0
  local bell = buffs.golden_bell_ticks or 0
  local lx, ly = local_snake.x_m, local_snake.y_m
  if self._last_local_eid ~= eid then
    self._last_local_eid = eid
    self._prev_prot_ticks = prot
    self._prev_bell_ticks = bell
    self._prev_danger = false
  else
    local prev_inv = math.max(self._prev_prot_ticks, self._prev_bell_ticks)
    local cur_inv = math.max(prot, bell)
    if prev_inv > SHIELD_WARN_TICKS and cur_inv > 0 and cur_inv <= SHIELD_WARN_TICKS then
      self:_emit_audio(0, ET.SKILL_EXPIRE, "DangerWarning", true, lx, ly, 64, 1.30)
    elseif prev_inv > 0 and cur_inv == 0 then
      self:_emit_audio(0, ET.SKILL_EXPIRE, "ShieldBreak", true, lx, ly, 78, 0.92)
    end
    self._prev_prot_ticks, self._prev_bell_ticks = prot, bell
  end

  local steer = view.local_steer
  local danger = steer ~= nil and steer.danger_active == true
  if danger and not self._prev_danger and (self._clock_s - self._last_danger_warn_s) >= DANGER_WARN_COOLDOWN_S then
    self._last_danger_warn_s = self._clock_s
    self:_emit_audio(0, ET.DEATH, "DangerWarning", true, lx, ly, 56, 1.45)
  end
  self._prev_danger = danger
end

-- 按复活等待总时长计算自适应阵亡短定格时长（满级减时卡 <=1.5s 自动缩短至 0.20s）。
function FeedbackRouter.resolve_death_hold_s(total_ticks)
  if type(total_ticks) == "number" and total_ticks > 0 and total_ticks <= DEATH_HOLD_SHORT_THRESHOLD_TICKS then
    return DEATH_HOLD_SHORT_S
  end
  return DEATH_HOLD_NORMAL_S
end

-- 取走本帧待消费的反馈指令列表（复用内部数组缓冲，零热路径建表）。
function FeedbackRouter:drain_into()
  local out, n = self._out, self._count
  for i = 1, n do out[i] = self._slots[i] end
  for i = n + 1, #out do out[i] = nil end
  self._count = 0
  return out, n
end

FeedbackRouter.SKILL_CAST_FEEDBACK = SKILL_CAST_FEEDBACK
FeedbackRouter.SKILL_HIT_FEEDBACK = SKILL_HIT_FEEDBACK
FeedbackRouter.DEATH_HOLD_NORMAL_S = DEATH_HOLD_NORMAL_S
FeedbackRouter.DEATH_HOLD_SHORT_S = DEATH_HOLD_SHORT_S

return FeedbackRouter
