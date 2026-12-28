-- 本地蛇客户端预测、服务端状态和解与视觉平滑器（零引擎依赖、预分配零热路径分配）。
-- 复用 common.arena_rules.api 的 MovementStep 与 Formulas，保证双端转向与沿墙物理单一真源。
local Kernel = require("common.arena_rules.api")

local Config, Formulas, MovementStep = Kernel.Config, Kernel.Formulas, Kernel.MovementStep
local sqrt, abs, atan, floor, min, max, exp = math.sqrt, math.abs, math.atan, math.floor, math.min, math.max, math.exp
local TICK_RATE = Config.TICK_RATE
local TICK_S = 1 / TICK_RATE
local MAX_TURN_RAD_PER_TICK = MovementStep.MAX_TURN_RAD_PER_TICK
local HALF_WIDTH_M, HALF_HEIGHT_M = MovementStep.HALF_WIDTH_M, MovementStep.HALF_HEIGHT_M
local MAX_SEGMENTS = Config.SCORE.MAX_SEGMENTS

local INPUT_HISTORY_CAP = 64
local PATH_CAP = 1024
local MAX_PREDICT_AHEAD_TICKS = 7
local MAX_PREDICT_AHEAD_S = MAX_PREDICT_AHEAD_TICKS * TICK_S
local RECONCILE_IGNORE_M = 0.02
local RECONCILE_SNAP_M = 4.0
local SMOOTH_DECAY_RATE_PER_S = 14.0

local function clamp(value, lo, hi)
  if value < lo then return lo end
  if value > hi then return hi end
  return value
end

local function ring_index(start, cap, offset)
  return ((start - 1 + offset) % cap) + 1
end

local function append_path(actor, x_m, y_m)
  local count, cap = actor.path_count, PATH_CAP
  if count <= 0 then
    actor.path_start, actor.path_count, actor.path_total_len = 1, 1, 0
    actor.path_x[1], actor.path_y[1] = x_m, y_m
    return
  end
  local newest = ring_index(actor.path_start, cap, count - 1)
  local dx, dy = x_m - actor.path_x[newest], y_m - actor.path_y[newest]
  local seg_len = sqrt(dx * dx + dy * dy)
  if seg_len <= 1e-9 then return end
  if count >= cap then
    -- 环形缓冲满时弹出最旧点保持定长零分配。
    local second = actor.path_start < cap and (actor.path_start + 1) or 1
    local odx = actor.path_x[second] - actor.path_x[actor.path_start]
    local ody = actor.path_y[second] - actor.path_y[actor.path_start]
    actor.path_total_len = max(0, actor.path_total_len - sqrt(odx * odx + ody * ody))
    actor.path_start, count = second, count - 1
  end
  local slot = ring_index(actor.path_start, cap, count)
  actor.path_x[slot], actor.path_y[slot] = x_m, y_m
  actor.path_count = count + 1
  actor.path_total_len = actor.path_total_len + seg_len
end

local function trim_path(actor, segment_count, spacing_m)
  local max_keep_m = (segment_count + 2) * spacing_m
  local count, start = actor.path_count, actor.path_start
  local px, py, total_len = actor.path_x, actor.path_y, actor.path_total_len
  while count >= 2 do
    local second = start < PATH_CAP and (start + 1) or 1
    local dx, dy = px[second] - px[start], py[second] - py[start]
    local first_len = sqrt(dx * dx + dy * dy)
    if total_len - first_len < max_keep_m then break end
    total_len = total_len - first_len
    start, count = second, count - 1
  end
  actor.path_start, actor.path_count, actor.path_total_len = start, count, total_len
end

local function seed_path_from_snake(actor, snake)
  actor.path_start, actor.path_count, actor.path_total_len = 1, 0, 0
  local segs = snake.segments
  local n = segs ~= nil and #segs or 0
  for i = n, 1, -1 do
    append_path(actor, segs[i].x_m, segs[i].y_m)
  end
  append_path(actor, snake.x_m, snake.y_m)
end

local function sample_segments(actor, head_x, head_y, seg_count, spacing_m, out_x, out_y)
  if seg_count <= 0 then return end
  local count = actor.path_count
  if count <= 0 then
    for i = 1, seg_count do out_x[i], out_y[i] = head_x, head_y end
    return
  end
  local px, py, start = actor.path_x, actor.path_y, actor.path_start
  local cur_x, cur_y = head_x, head_y
  local target_dist, travelled, seg_idx = spacing_m, 0.0, 1
  local slot = ring_index(start, PATH_CAP, count - 1)
  for step_i = 1, count do
    local next_x, next_y = px[slot], py[slot]
    local dx, dy = next_x - cur_x, next_y - cur_y
    local seg_len = sqrt(dx * dx + dy * dy)
    if seg_len > 1e-9 then
      while seg_idx <= seg_count and travelled + seg_len >= target_dist do
        local ratio = (target_dist - travelled) / seg_len
        out_x[seg_idx], out_y[seg_idx] = cur_x + dx * ratio, cur_y + dy * ratio
        seg_idx = seg_idx + 1
        target_dist = target_dist + spacing_m
      end
      travelled = travelled + seg_len
    end
    cur_x, cur_y = next_x, next_y
    if seg_idx > seg_count then return end
    if step_i < count then slot = slot > 1 and (slot - 1) or PATH_CAP end
  end
  while seg_idx <= seg_count do
    out_x[seg_idx], out_y[seg_idx] = cur_x, cur_y
    seg_idx = seg_idx + 1
  end
end

local function compute_kinematics(self, ahead_ticks)
  local sb = self._auth_speed_boots_ticks > ahead_ticks
  local gb = self._auth_golden_bell_ticks > ahead_ticks
  local gi = self._auth_giantize_ticks > ahead_ticks
  local speed_mps = Formulas.effectiveSpeedMps(
    self._auth_speed_tier, 0, sb, self._auth_mud_slowed, gb
  )
  local diameter_m = Formulas.effectiveDiameterM(self._auth_size_tier, 0, gi)
  local spacing_m = Formulas.effectiveFollowSpacingM(self._auth_size_tier, 0, gi)
  return speed_mps, diameter_m * 0.5, spacing_m
end

local function step_pred_one_tick(self, ahead_tick_index)
  local speed_mps, radius_m, spacing_m = compute_kinematics(self, ahead_tick_index)
  local pred = self._pred
  local limit_x, limit_y = MovementStep.advance_head(
    pred, radius_m, speed_mps * TICK_S, MAX_TURN_RAD_PER_TICK, append_path
  )
  append_path(pred, pred.x_m, pred.y_m)
  trim_path(pred, self._auth_segment_count, spacing_m)
  pred.x_m = clamp(pred.x_m, -limit_x, limit_x)
  pred.y_m = clamp(pred.y_m, -limit_y, limit_y)
end

local function compute_display_pose(self)
  local pred, sub = self._pred, self._sub_actor
  local rem_s = max(0.0, self._pred_clock_s - self._pred_ticks_ahead * TICK_S)
  local speed_mps, radius_m, spacing_m = compute_kinematics(self, self._pred_ticks_ahead)
  local limit_x, limit_y = HALF_WIDTH_M - radius_m, HALF_HEIGHT_M - radius_m
  if rem_s > 1e-6 then
    sub.x_m, sub.y_m, sub.heading_rad = pred.x_m, pred.y_m, pred.heading_rad
    sub.has_direction_input, sub.target_heading_rad = pred.has_direction_input, pred.target_heading_rad
    sub.wall_turn_sign, sub.wall_tangent_rad, sub.leaving_corner =
      pred.wall_turn_sign, pred.wall_tangent_rad, pred.leaving_corner
    limit_x, limit_y = MovementStep.advance_head(
      sub, radius_m, speed_mps * rem_s, MAX_TURN_RAD_PER_TICK * (rem_s * TICK_RATE), nil
    )
    self._disp_x, self._disp_y, self._disp_heading = sub.x_m, sub.y_m, sub.heading_rad
  else
    self._disp_x, self._disp_y, self._disp_heading = pred.x_m, pred.y_m, pred.heading_rad
  end
  self._vis_x = clamp(self._disp_x + self._smooth_x, -limit_x, limit_x)
  self._vis_y = clamp(self._disp_y + self._smooth_y, -limit_y, limit_y)
  self._vis_heading = MovementStep.normalize_angle(self._disp_heading + self._smooth_h)
  sample_segments(pred, self._disp_x, self._disp_y, self._auth_segment_count, spacing_m, self._seg_x, self._seg_y)
  if self._smooth_x ~= 0 or self._smooth_y ~= 0 then
    local sx, sy, ox, oy = self._seg_x, self._seg_y, self._smooth_x, self._smooth_y
    local w = 1.0
    for i = 1, self._auth_segment_count do
      w = w * 0.65
      if w < 0.01 then break end
      sx[i] = clamp(sx[i] + ox * w, -HALF_WIDTH_M, HALF_WIDTH_M)
      sy[i] = clamp(sy[i] + oy * w, -HALF_HEIGHT_M, HALF_HEIGHT_M)
    end
  end
end

local function clear_input_history(self)
  self._hist_head, self._hist_count = 1, 0
end

local function drop_acked_inputs(self, ack_seq)
  if ack_seq == nil then return end
  local hist, head, count = self._hist, self._hist_head, self._hist_count
  while count > 0 and hist[head].seq <= ack_seq do
    local entry = assert(hist[head])
    self._has_acked_input = true
    self._acked_has_input = entry.has_input
    self._acked_target_rad = entry.target_rad
    head = head < INPUT_HISTORY_CAP and (head + 1) or 1
    count = count - 1
  end
  self._hist_head, self._hist_count = head, count
end

local function apply_input_to_pred(pred, has_input, target_rad)
  if has_input then
    pred.has_direction_input = true
    pred.target_heading_rad = target_rad
  else
    pred.has_direction_input = false
    pred.wall_turn_sign, pred.leaving_corner = 0, false
    pred.target_heading_rad = pred.heading_rad
  end
end

local function copy_auth_attrs(self, snake)
  local attrs, buffs = snake.attributes, snake.buffs
  self._auth_speed_tier = attrs ~= nil and (attrs.speed_tier or 0) or 0
  self._auth_size_tier = attrs ~= nil and (attrs.size_tier or 0) or 0
  self._auth_speed_boots_ticks = buffs ~= nil and (buffs.speed_boots_ticks or 0) or 0
  self._auth_giantize_ticks = buffs ~= nil and (buffs.giantize_ticks or 0) or 0
  self._auth_golden_bell_ticks = buffs ~= nil and (buffs.golden_bell_ticks or 0) or 0
  self._auth_mud_slowed = buffs ~= nil and buffs.mud_slowed == true or false
  self._auth_segment_count = snake.segments ~= nil and min(#snake.segments, MAX_SEGMENTS) or 0
end

---@class ClientPredictorInputSlot
---@field seq integer
---@field has_input boolean
---@field target_rad number
---@field pred_tick integer

---@class ClientPredictorActor
---@field x_m number
---@field y_m number
---@field heading_rad number
---@field has_direction_input boolean
---@field target_heading_rad number
---@field wall_turn_sign integer
---@field wall_tangent_rad number
---@field leaving_corner boolean
---@field path_x number[]
---@field path_y number[]
---@field path_start integer
---@field path_count integer
---@field path_total_len number

---@class ClientLocalPredictor
---@field _enabled boolean
---@field _has_snake boolean
---@field _entity_id integer?
---@field _auth_tick integer
---@field _auth_speed_tier integer
---@field _auth_size_tier integer
---@field _auth_speed_boots_ticks integer
---@field _auth_giantize_ticks integer
---@field _auth_golden_bell_ticks integer
---@field _auth_mud_slowed boolean
---@field _auth_segment_count integer
---@field _cur_has_input boolean
---@field _cur_target_rad number
---@field _has_acked_input boolean
---@field _acked_has_input boolean
---@field _acked_target_rad number
---@field _hist ClientPredictorInputSlot[]
---@field _hist_head integer
---@field _hist_count integer
---@field _pred_clock_s number
---@field _pred_ticks_ahead integer
---@field _pred ClientPredictorActor
---@field _sub_actor table
---@field _seg_x number[]
---@field _seg_y number[]
---@field _disp_x number
---@field _disp_y number
---@field _disp_heading number
---@field _vis_x number
---@field _vis_y number
---@field _vis_heading number
---@field _smooth_x number
---@field _smooth_y number
---@field _smooth_h number
---@field _reconcile_count integer
---@field _last_reconcile_err_m number
---@field _max_reconcile_err_m number
local LocalPredictor = {}
LocalPredictor.__index = LocalPredictor

---@return ClientLocalPredictor
function LocalPredictor.new()
  ---@type ClientPredictorInputSlot[]
  local hist = {}
  ---@type number[]
  local path_x, path_y, seg_x, seg_y = {}, {}, {}, {}
  for i = 1, INPUT_HISTORY_CAP do
    hist[i] = { seq = 0, has_input = false, target_rad = 0.0, pred_tick = 0 }
  end
  for i = 1, PATH_CAP do path_x[i], path_y[i] = 0.0, 0.0 end
  for i = 1, MAX_SEGMENTS do seg_x[i], seg_y[i] = 0.0, 0.0 end
  ---@type ClientPredictorActor
  local pred = {
    x_m = 0.0, y_m = 0.0, heading_rad = 0.0,
    has_direction_input = false, target_heading_rad = 0.0,
    wall_turn_sign = 0, wall_tangent_rad = 0.0, leaving_corner = false,
    path_x = path_x, path_y = path_y, path_start = 1, path_count = 0, path_total_len = 0.0,
  }
  return setmetatable({
    _enabled = false,
    _has_snake = false,
    _entity_id = nil,
    _auth_tick = 0,
    _auth_speed_tier = 0,
    _auth_size_tier = 0,
    _auth_speed_boots_ticks = 0,
    _auth_giantize_ticks = 0,
    _auth_golden_bell_ticks = 0,
    _auth_mud_slowed = false,
    _auth_segment_count = 0,
    _cur_has_input = false,
    _cur_target_rad = 0.0,
    _has_acked_input = false,
    _acked_has_input = false,
    _acked_target_rad = 0.0,
    _hist = hist,
    _hist_head = 1,
    _hist_count = 0,
    _pred_clock_s = 0.0,
    _pred_ticks_ahead = 0,
    _pred = pred,
    _sub_actor = {
      x_m = 0.0, y_m = 0.0, heading_rad = 0.0,
      has_direction_input = false, target_heading_rad = 0.0,
      wall_turn_sign = 0, wall_tangent_rad = 0.0, leaving_corner = false,
    },
    _seg_x = seg_x,
    _seg_y = seg_y,
    _disp_x = 0.0, _disp_y = 0.0, _disp_heading = 0.0,
    _vis_x = 0.0, _vis_y = 0.0, _vis_heading = 0.0,
    _smooth_x = 0.0, _smooth_y = 0.0, _smooth_h = 0.0,
    _reconcile_count = 0,
    _last_reconcile_err_m = 0.0,
    _max_reconcile_err_m = 0.0,
  }, LocalPredictor)
end

function LocalPredictor:is_active()
  return self._enabled and self._has_snake
end

function LocalPredictor:entity_id()
  return self._entity_id
end

function LocalPredictor:set_desired_direction(dx, dy)
  self._enabled = true
  local has_input = (dx ~= 0 or dy ~= 0)
  local target_rad = has_input and atan(dy, dx) or self._pred.heading_rad
  self._cur_has_input, self._cur_target_rad = has_input, target_rad
  if self._has_snake then
    apply_input_to_pred(self._pred, has_input, target_rad)
    compute_display_pose(self)
  end
end

function LocalPredictor:record_input(seq, dx, dy)
  self._enabled = true
  local has_input = (dx ~= 0 or dy ~= 0)
  local target_rad = has_input and atan(dy, dx) or self._pred.heading_rad
  self._cur_has_input, self._cur_target_rad = has_input, target_rad
  local hist, head, count = self._hist, self._hist_head, self._hist_count
  if count >= INPUT_HISTORY_CAP then
    head = head < INPUT_HISTORY_CAP and (head + 1) or 1
    count = count - 1
  end
  local slot = hist[ring_index(head, INPUT_HISTORY_CAP, count)]
  slot.seq = seq
  slot.has_input = has_input
  slot.target_rad = target_rad
  slot.pred_tick = self._auth_tick + self._pred_ticks_ahead + 1
  self._hist_head, self._hist_count = head, count + 1
  if self._has_snake then
    apply_input_to_pred(self._pred, has_input, target_rad)
    compute_display_pose(self)
  end
end

function LocalPredictor:reset()
  self._has_snake, self._entity_id = false, nil
  self._pred_clock_s, self._pred_ticks_ahead = 0.0, 0
  self._smooth_x, self._smooth_y, self._smooth_h = 0.0, 0.0, 0.0
  self._has_acked_input, self._acked_has_input, self._acked_target_rad = false, false, 0.0
  clear_input_history(self)
end

function LocalPredictor:reconcile(snapshot_tick, local_snake, ack_seq)
  if local_snake == nil then
    self:reset()
    return
  end
  local is_new = (not self._has_snake) or (self._entity_id ~= local_snake.entity_id)
  local old_vx, old_vy, old_vh = self._vis_x, self._vis_y, self._vis_heading
  local prev_est_tick_f = self._auth_tick + (self._pred_clock_s * TICK_RATE)

  copy_auth_attrs(self, local_snake)
  self._entity_id, self._auth_tick, self._has_snake = local_snake.entity_id, snapshot_tick, true

  local pred = self._pred
  pred.x_m, pred.y_m, pred.heading_rad = local_snake.x_m, local_snake.y_m, local_snake.heading_rad
  pred.wall_turn_sign, pred.wall_tangent_rad, pred.leaving_corner = 0, 0, false
  seed_path_from_snake(pred, local_snake)

  if is_new or not self._enabled then
    drop_acked_inputs(self, ack_seq)
    if is_new then
      self._has_acked_input, self._acked_has_input, self._acked_target_rad = false, false, 0.0
    end
    self._pred_clock_s, self._pred_ticks_ahead = 0.0, 0
    self._smooth_x, self._smooth_y, self._smooth_h = 0.0, 0.0, 0.0
    apply_input_to_pred(pred, self._cur_has_input, self._cur_target_rad)
    compute_display_pose(self)
    return
  end

  drop_acked_inputs(self, ack_seq)

  local raw_ahead = clamp(prev_est_tick_f - snapshot_tick, 0.0, MAX_PREDICT_AHEAD_TICKS)
  local hist, head, count = self._hist, self._hist_head, self._hist_count
  -- 计算合理超前基线并对偶发卡顿/抖动产生的超额预测施加负反馈回拉，防止预测时钟永久锁死在上限。
  local needed_ahead = 1.0
  if count > 0 then
    local newest = assert(hist[ring_index(head, INPUT_HISTORY_CAP, count - 1)])
    local span = newest.pred_tick - snapshot_tick
    if span > needed_ahead then needed_ahead = min(span, MAX_PREDICT_AHEAD_TICKS) end
  end
  local ahead_f = raw_ahead
  if ahead_f > needed_ahead then
    ahead_f = needed_ahead + (ahead_f - needed_ahead) * 0.75
  end
  local replay_ticks = floor(ahead_f)
  local rem_s = (ahead_f - replay_ticks) * TICK_S
  local hist_idx = 0

  -- 重放未确认输入：先恢复 snapshot_tick 时刻已确认的持续方向（而非提前覆盖为当前最新输入），
  -- 再按每条未确认输入的目标预测拍号依次切换。
  if self._has_acked_input then
    apply_input_to_pred(pred, self._acked_has_input, self._acked_target_rad)
  elseif count == 0 then
    apply_input_to_pred(pred, self._cur_has_input, self._cur_target_rad)
  else
    apply_input_to_pred(pred, false, pred.heading_rad)
  end
  for k = 1, replay_ticks do
    local sim_tick = snapshot_tick + k
    while hist_idx < count do
      local entry = assert(hist[ring_index(head, INPUT_HISTORY_CAP, hist_idx)])
      if entry.pred_tick <= sim_tick then
        apply_input_to_pred(pred, entry.has_input, entry.target_rad)
        hist_idx = hist_idx + 1
      else
        break
      end
    end
    step_pred_one_tick(self, k - 1)
  end
  while hist_idx < count do
    local entry = assert(hist[ring_index(head, INPUT_HISTORY_CAP, hist_idx)])
    apply_input_to_pred(pred, entry.has_input, entry.target_rad)
    hist_idx = hist_idx + 1
  end
  apply_input_to_pred(pred, self._cur_has_input, self._cur_target_rad)

  self._pred_ticks_ahead = replay_ticks
  self._pred_clock_s = replay_ticks * TICK_S + rem_s
  self._smooth_x, self._smooth_y, self._smooth_h = 0, 0, 0
  compute_display_pose(self)

  local err_x, err_y = old_vx - self._disp_x, old_vy - self._disp_y
  local err_h = MovementStep.normalize_angle(old_vh - self._disp_heading)
  local err_dist = sqrt(err_x * err_x + err_y * err_y)
  self._reconcile_count = self._reconcile_count + 1
  self._last_reconcile_err_m = err_dist
  if err_dist > self._max_reconcile_err_m then self._max_reconcile_err_m = err_dist end

  if err_dist > RECONCILE_IGNORE_M and err_dist <= RECONCILE_SNAP_M then
    self._smooth_x, self._smooth_y, self._smooth_h = err_x, err_y, err_h
  elseif abs(err_h) > 0.02 and err_dist <= RECONCILE_SNAP_M then
    self._smooth_h = err_h
  end
  compute_display_pose(self)
end

function LocalPredictor:advance(dt)
  if not self._enabled or not self._has_snake then return end
  local step_dt = min(dt, 0.05)
  if self._smooth_x ~= 0 or self._smooth_y ~= 0 or self._smooth_h ~= 0 then
    local decay = exp(-SMOOTH_DECAY_RATE_PER_S * step_dt)
    self._smooth_x = self._smooth_x * decay
    self._smooth_y = self._smooth_y * decay
    self._smooth_h = self._smooth_h * decay
    if self._smooth_x * self._smooth_x + self._smooth_y * self._smooth_y < 1e-6 then
      self._smooth_x, self._smooth_y = 0, 0
    end
    if abs(self._smooth_h) < 1e-5 then self._smooth_h = 0 end
  end
  self._pred_clock_s = min(self._pred_clock_s + step_dt, MAX_PREDICT_AHEAD_S)
  local target_ticks = floor(self._pred_clock_s * TICK_RATE + 1e-9)
  while self._pred_ticks_ahead < target_ticks do
    step_pred_one_tick(self, self._pred_ticks_ahead)
    self._pred_ticks_ahead = self._pred_ticks_ahead + 1
  end
  compute_display_pose(self)
end

function LocalPredictor:write_into_snake(target_backing, seg_backings, seg_view_cache, seg_views, prev_seg_count, ro_fn)
  target_backing.x_m, target_backing.y_m, target_backing.heading_rad = self._vis_x, self._vis_y, self._vis_heading
  local seg_count, sx, sy = self._auth_segment_count, self._seg_x, self._seg_y
  for j = 1, seg_count do
    local sb = seg_backings[j]
    if sb == nil then
      sb = { x_m = 0, y_m = 0 }
      seg_backings[j], seg_view_cache[j] = sb, ro_fn(sb)
    end
    seg_views[j] = seg_view_cache[j]
    sb.x_m, sb.y_m = sx[j], sy[j]
  end
  for j = seg_count + 1, prev_seg_count do seg_views[j] = nil end
  return seg_count
end

function LocalPredictor:steer_feedback()
  if not self._enabled or not self._has_snake or not self._cur_has_input then
    return false, self._vis_heading, 0
  end
  local delta = MovementStep.normalize_angle(self._cur_target_rad - self._vis_heading)
  return true, self._cur_target_rad, delta
end

function LocalPredictor:stats()
  return {
    active = self:is_active(),
    reconcile_count = self._reconcile_count,
    last_reconcile_err_m = self._last_reconcile_err_m,
    max_reconcile_err_m = self._max_reconcile_err_m,
    pending_inputs = self._hist_count,
    ahead_ticks = self._pred_ticks_ahead,
  }
end

return LocalPredictor
