-- 战场视图内部投影与相机目标：消费归一化快照，拆分远端 Jitter Buffer 插值与本地预测/和解双时间轴。
-- 上游 validate_message / decode 已为每条快照递归新建行表，环形缓冲直接持有其行引用而不二次深拷贝。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local LocalPredictor = require("client.arena_view.local_predictor")

local Formulas, Config, freeze = Kernel.Formulas, Kernel.Config, Kernel.freeze
local ERRORS, TWO_PI, TICK_RATE, EMPTY = Protocol.ERRORS, math.pi * 2, Config.TICK_RATE, {}
local RO_PREFIX, PITCH_DEG = "视觉反馈只读视图，禁止修改字段: ", Config.CAMERA.PITCH_DEG
-- 55° 俯视基准视距需覆盖 20 m 投掷落点，并为蛇体直径留出双倍余量；
-- 2026-12 实机标定：将长大拉远斜率由 0.25 放缓至 0.15，兼顾最大体型下道具清晰度与四向 20 m 落点屏内可见。
local BASE_DISTANCE_M = (Config.SKILLS.InkBomb.CAST_DISTANCE_M + Config.SNAKE.BASE_DIAMETER_M * 2)
  / math.cos(PITCH_DEG * math.pi / 180)
local SIZE_DISTANCE_GAIN, DISTANCE_SMOOTHING_RATE_PER_S, SNAP_EPSILON_M = 0.15, 6, 1e-4
local HALF_WIDTH_M, HALF_HEIGHT_M = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local RING_CAPACITY = 8
local SNAP_INTERVAL_TICKS = Protocol.SNAPSHOT.INTERVAL_TICKS
-- 首包无 _prev 最多外推 3 拍（100 ms）消除出生定帧；轻微晚到最多外推 1.5 拍（50 ms）平滑抖动。
local FIRST_PACKET_EXTRAP_MAX_TICKS = SNAP_INTERVAL_TICKS
local LATE_EXTRAP_MAX_TICKS = 1.5
local EXTRAP_MOVE_EPS_SQ = 1e-8
local JITTER_MAX_TICKS, MAX_BUFFER_DELAY_TICKS = 3.0, 5.0
local CLOCK_RATE_MIN, CLOCK_RATE_MAX, CLOCK_CATCHUP_GAIN = 0.92, 1.08, 0.15
-- 双时间轴远端蛇头有界速度视觉补偿（仅在本地预测激活时生效，角速度高时平滑衰减至 0 防急转过冲）。
local REMOTE_COMP_MAX_S = 0.050
local REMOTE_COMP_TURN_DAMP_REF = Kernel.MovementStep.MAX_TURN_RAD_PER_TICK * 0.75
-- 本地蛇前方动态危险预警窗口（TTC <= 0.30s）。
local DANGER_TTC_WINDOW_S = 0.30
local DANGER_LATERAL_MARGIN_M = 0.35

local UPGRADE_KEYS = {}
for _, key in pairs(Protocol.UPGRADES) do UPGRADE_KEYS[#UPGRADE_KEYS + 1] = key end
table.sort(UPGRADE_KEYS)

local LP_FIELDS = {
  "entity_id", "account_id", "gold_beans", "paradise_coins",
  "lifetime_revive_count", "session_revive_count", "last_input_seq",
}
local SHOP_ITEM_FIELDS = { "level", "max_level", "price_gold_beans", "at_max_level", "unavailable" }
local REVIVE_FIELDS = {
  "death_x_m", "death_y_m", "remaining_ticks", "total_ticks",
  "death_cause", "pre_death_score", "pre_death_segments", "pre_death_held_skill",
}
local SNAKE_FIELDS = { "entity_id", "kind", "account_id", "color_index", "score", "held_skill", "leaving" }
local ATTR_FIELDS = { "speed_tier", "size_tier", "magnet_tier" }
local BUFF_FIELDS = {
  "speed_boots_ticks", "giantize_ticks", "vacuum_ticks", "golden_bell_ticks", "protection_ticks", "mud_slowed",
}
local PICKUP_FIELDS = { "entity_id", "pickup_kind", "pool", "expires_in_ticks", "cooldown_entity_id", "cooldown_ticks" }

local function ro(t)
  return freeze(t, RO_PREFIX, true)
end

local function clamp(value, lower, upper)
  if value < lower then return lower end
  if value > upper then return upper end
  return value
end

local function is_valid_dt(dt)
  return type(dt) == "number" and dt == dt and dt > 0 and dt ~= math.huge
end

local function copy_or_clear(dst, src, fields)
  if src ~= nil then
    for i = 1, #fields do dst[fields[i]] = src[fields[i]] end
  else
    for i = 1, #fields do dst[fields[i]] = nil end
  end
end

local function index_by_id(list, map)
  for id in pairs(map) do map[id] = nil end
  for i = 1, #list do map[list[i].entity_id] = list[i] end
end

local function sync_local_player(record, source)
  local backing = record.backing
  copy_or_clear(backing, source, LP_FIELDS)
  copy_or_clear(record.upgrades_backing, source ~= nil and source.upgrades or nil, UPGRADE_KEYS)
  local shop = source ~= nil and source.shop or nil
  for i = 1, #UPGRADE_KEYS do
    local key = UPGRADE_KEYS[i]
    local src, dst = shop ~= nil and shop[key] or nil, record.shop_item_backings[key]
    copy_or_clear(dst, src, SHOP_ITEM_FIELDS)
    if src ~= nil then dst.unavailable = src.unavailable == true end
  end
  backing.shop = shop ~= nil and record.shop or nil
  local revive = source ~= nil and source.revive or nil
  copy_or_clear(record.revive_backing, revive, REVIVE_FIELDS)
  local mode_count = 0
  if revive ~= nil then
    local modes = revive.available_modes
    mode_count = #modes
    for i = 1, mode_count do record.modes_backing[i] = modes[i] end
  end
  for i = mode_count + 1, record.mode_count do record.modes_backing[i] = nil end
  record.mode_count = mode_count
  record.revive_backing.available_modes = revive ~= nil and record.modes or nil
  backing.revive = revive ~= nil and record.revive or nil
end

local function sync_out_list(
  out_list, view_backing, current_items, from_by_id, to_by_id, prev_count, alpha, extrap_ticks,
  is_snake, predictor, local_eid, span_ticks, has_timed_snap, consumed_pickups, current_tick,
  opt_skill, opt_skill_eid, opt_skill_tick
)
  local count = #current_items
  local use_pred = is_snake and predictor ~= nil and predictor:is_active() and local_eid ~= nil
  local apply_remote_comp = use_pred and has_timed_snap == true
  local write_idx = 0
  for i = 1, count do
    local latest = current_items[i]
    local eid = latest.entity_id
    local skip = (not is_snake) and consumed_pickups ~= nil
      and consumed_pickups[eid] ~= nil and consumed_pickups[eid] >= (current_tick or 0)
    if not skip then
      write_idx = write_idx + 1
      local out = out_list[write_idx]
      if out == nil then
        if is_snake then
          local attr_b, buff_b, seg_v = {}, {}, {}
          local b = { attributes = ro(attr_b), buffs = ro(buff_b), segments = ro(seg_v) }
          out = {
            backing = b, view = ro(b), attr_backing = attr_b, buff_backing = buff_b,
            seg_backings = {}, seg_view_cache = {}, seg_views = seg_v, segment_count = 0,
          }
        else
          local b = {}
          out = { backing = b, view = ro(b) }
        end
        out_list[write_idx] = out
      end
      local target = out.backing
      if use_pred and eid == local_eid and predictor:entity_id() == local_eid then
        copy_or_clear(target, latest, SNAKE_FIELDS)
        if target.held_skill == nil and opt_skill ~= nil and opt_skill_eid == eid
          and (current_tick or 0) < (opt_skill_tick or 0) then
          target.held_skill = opt_skill
        end
        copy_or_clear(out.attr_backing, latest.attributes, ATTR_FIELDS)
        copy_or_clear(out.buff_backing, latest.buffs, BUFF_FIELDS)
        out.segment_count = predictor:write_into_snake(
          target, out.seg_backings, out.seg_view_cache, out.seg_views, out.segment_count, ro
        )
        view_backing[write_idx] = out.view
      else
        -- 离散状态（存活、积分、属性、Buff、技能）始终取自最新快照；连续空间位姿走 Jitter Buffer 插值区间。
        local to = (to_by_id ~= nil and to_by_id[eid]) or latest
        local from = from_by_id ~= nil and from_by_id[eid] or nil
        local interp = from ~= nil and alpha < 1
        ---@type number
        local extrap_dist_m = 0.0
        local extrap_heading = nil
        local comp_dx, comp_dy = 0.0, 0.0
        local lim_x, lim_y
        if interp then
          target.x_m, target.y_m = from.x_m + (to.x_m - from.x_m) * alpha, from.y_m + (to.y_m - from.y_m) * alpha
        elseif is_snake and extrap_ticks > 0 and latest.leaving ~= true and to == latest then
          local can_extrap = from == nil
          if not can_extrap then
            local mvx, mvy = to.x_m - from.x_m, to.y_m - from.y_m
            can_extrap = (mvx * mvx + mvy * mvy) > EXTRAP_MOVE_EPS_SQ
          end
          if can_extrap then
            local attrs, buffs = latest.attributes, latest.buffs
            local speed_mps = Formulas.effectiveSpeedMps(
              attrs ~= nil and attrs.speed_tier or 0, 0,
              buffs ~= nil and (buffs.speed_boots_ticks or 0) > 0,
              buffs ~= nil and buffs.mud_slowed == true,
              buffs ~= nil and (buffs.golden_bell_ticks or 0) > 0
            )
            local radius_m = Formulas.effectiveDiameterM(
              attrs ~= nil and attrs.size_tier or 0, 0,
              buffs ~= nil and (buffs.giantize_ticks or 0) > 0
            ) * 0.5
            extrap_dist_m = speed_mps * (extrap_ticks / TICK_RATE)
            local heading = to.heading_rad or 0
            if from ~= nil and span_ticks ~= nil and span_ticks > 0 then
              local d_rad = (heading - (from.heading_rad or heading) + math.pi) % TWO_PI - math.pi
              local ang_vel = clamp(d_rad / span_ticks, -Kernel.MovementStep.MAX_TURN_RAD_PER_TICK, Kernel.MovementStep.MAX_TURN_RAD_PER_TICK)
              extrap_heading = (heading + ang_vel * extrap_ticks + math.pi) % TWO_PI - math.pi
            end
            lim_x, lim_y = HALF_WIDTH_M - radius_m, HALF_HEIGHT_M - radius_m
            target.x_m = clamp(to.x_m + math.cos(heading) * extrap_dist_m, -lim_x, lim_x)
            target.y_m = clamp(to.y_m + math.sin(heading) * extrap_dist_m, -lim_y, lim_y)
          else
            target.x_m, target.y_m = to.x_m, to.y_m
          end
        else
          target.x_m, target.y_m = to.x_m, to.y_m
        end
        if is_snake then
          copy_or_clear(target, latest, SNAKE_FIELDS)
          if eid == local_eid and target.held_skill == nil and opt_skill ~= nil
            and opt_skill_eid == eid and (current_tick or 0) < (opt_skill_tick or 0) then
            target.held_skill = opt_skill
          end
          copy_or_clear(out.attr_backing, latest.attributes, ATTR_FIELDS)
          copy_or_clear(out.buff_backing, latest.buffs, BUFF_FIELDS)
          if interp then
            local d_rad = (to.heading_rad - from.heading_rad + math.pi) % TWO_PI - math.pi
            target.heading_rad = (from.heading_rad + d_rad * alpha + math.pi) % TWO_PI - math.pi
          elseif extrap_heading ~= nil then
            target.heading_rad = extrap_heading
          else
            target.heading_rad = to.heading_rad
          end
          -- 双时间轴远端蛇 50ms 有界线性速度视觉补偿：显著降低迎面对撞 ghost_gap，急转时按角速度平滑衰减防过冲。
          if apply_remote_comp and eid ~= local_eid and latest.leaving ~= true and from ~= nil then
            local mvx, mvy = to.x_m - from.x_m, to.y_m - from.y_m
            if (mvx * mvx + mvy * mvy) > EXTRAP_MOVE_EPS_SQ then
              local attrs, buffs = latest.attributes, latest.buffs
              local speed_mps = Formulas.effectiveSpeedMps(
                attrs ~= nil and attrs.speed_tier or 0, 0,
                buffs ~= nil and (buffs.speed_boots_ticks or 0) > 0,
                buffs ~= nil and buffs.mud_slowed == true,
                buffs ~= nil and (buffs.golden_bell_ticks or 0) > 0
              )
              local radius_m = Formulas.effectiveDiameterM(
                attrs ~= nil and attrs.size_tier or 0, 0,
                buffs ~= nil and (buffs.giantize_ticks or 0) > 0
              ) * 0.5
              local turn_damp = 1.0
              if span_ticks ~= nil and span_ticks > 0 then
                local dr = math.abs((to.heading_rad - (from.heading_rad or to.heading_rad) + math.pi) % TWO_PI - math.pi)
                local ang_vel = dr / span_ticks
                turn_damp = clamp(1.0 - ang_vel / REMOTE_COMP_TURN_DAMP_REF, 0.0, 1.0)
              end
              local comp_dist = speed_mps * REMOTE_COMP_MAX_S * turn_damp
              if comp_dist > 1e-4 then
                local ch = target.heading_rad or 0
                comp_dx, comp_dy = math.cos(ch) * comp_dist, math.sin(ch) * comp_dist
                lim_x, lim_y = HALF_WIDTH_M - radius_m, HALF_HEIGHT_M - radius_m
                target.x_m = clamp(target.x_m + comp_dx, -lim_x, lim_x)
                target.y_m = clamp(target.y_m + comp_dy, -lim_y, lim_y)
              end
            end
          end
          local from_segs = interp and from.segments or nil
          local segs, seg_b, seg_cache, seg_v = to.segments, out.seg_backings, out.seg_view_cache, out.seg_views
          local seg_count = #segs
          local lead_x, lead_y = to.x_m, to.y_m
          for j = 1, seg_count do
            local sb = seg_b[j]
            if sb == nil then
              sb = { x_m = 0, y_m = 0 }
              seg_b[j], seg_cache[j] = sb, ro(sb)
            end
            seg_v[j] = seg_cache[j]
            local seg = segs[j]
            ---@type any
            local pseg = from_segs ~= nil and from_segs[j] or nil
            if pseg ~= nil then
              sb.x_m, sb.y_m = pseg.x_m + (seg.x_m - pseg.x_m) * alpha, pseg.y_m + (seg.y_m - pseg.y_m) * alpha
            elseif extrap_dist_m > 0 then
              local dx, dy = lead_x - seg.x_m, lead_y - seg.y_m
              local dist = math.sqrt(dx * dx + dy * dy)
              if dist > 1e-6 then
                local ratio = extrap_dist_m < dist and (extrap_dist_m / dist) or 1
                sb.x_m, sb.y_m = seg.x_m + dx * ratio, seg.y_m + dy * ratio
              else
                sb.x_m, sb.y_m = seg.x_m, seg.y_m
              end
            else
              sb.x_m, sb.y_m = seg.x_m, seg.y_m
            end
            if comp_dx ~= 0 or comp_dy ~= 0 then
              sb.x_m = clamp(sb.x_m + comp_dx, -HALF_WIDTH_M, HALF_WIDTH_M)
              sb.y_m = clamp(sb.y_m + comp_dy, -HALF_HEIGHT_M, HALF_HEIGHT_M)
            end
            lead_x, lead_y = seg.x_m, seg.y_m
          end
          for j = seg_count + 1, out.segment_count do seg_v[j] = nil end
          out.segment_count = seg_count
        else
          copy_or_clear(target, latest, PICKUP_FIELDS)
        end
        view_backing[write_idx] = out.view
      end
    end
  end
  for i = write_idx + 1, prev_count do view_backing[i] = nil end
  return write_idx
end

local function covering_mud_ticks(snake, placed)
  if not snake.buffs.mud_slowed then return nil end
  local remaining = 0
  for index = 1, #placed do
    local pool = placed[index]
    if pool.kind == Protocol.PLACED_KINDS.MUD_SWAMP and pool.owner_id ~= snake.entity_id
      and pool.activation_ticks == 0 and pool.remaining_ticks > remaining then
      local dx, dy = snake.x_m - pool.x_m, snake.y_m - pool.y_m
      if dx * dx + dy * dy <= pool.radius_m * pool.radius_m then remaining = pool.remaining_ticks end
    end
  end
  return remaining > 0 and remaining or nil
end

local function update_local_entity_id(self)
  local current, local_entity_id = self._curr, nil
  if current ~= nil then
    if self._local_player_present then local_entity_id = self._local_player.backing.entity_id end
    if local_entity_id == nil and self._local_account_id ~= nil then
      local snakes = current.snakes
      for i = 1, #snakes do
        if snakes[i].account_id == self._local_account_id then
          local_entity_id = snakes[i].entity_id
          break
        end
      end
    end
  end
  self._local_entity_id = local_entity_id
  local snake = current and current.snake_by_id[local_entity_id]
  self._view_backing.local_mud_pool_ticks = snake and covering_mud_ticks(snake, current.placed)
end

local function ring_slot(self, offset)
  return self._ring[((self._ring_head - 1 + offset) % RING_CAPACITY) + 1]
end

local function find_bracket(self, render_tick)
  local count = self._ring_count
  if count == 0 then return nil, nil end
  if count == 1 then return nil, ring_slot(self, 0) end
  local newest = ring_slot(self, count - 1)
  if render_tick >= newest.tick then
    return ring_slot(self, count - 2), newest
  end
  local oldest = ring_slot(self, 0)
  if render_tick <= oldest.tick then
    return oldest, ring_slot(self, 1)
  end
  for i = count - 1, 1, -1 do
    local prev_s, next_s = ring_slot(self, i - 1), ring_slot(self, i)
    if render_tick >= prev_s.tick then return prev_s, next_s end
  end
  return oldest, ring_slot(self, 1)
end

local function find_snake_by_eid(snakes, eid)
  if snakes == nil or eid == nil then return nil end
  for i = 1, #snakes do
    if snakes[i].entity_id == eid then return snakes[i] end
  end
  return nil
end

---@alias P1 { _cam_backing: table, _steer_backing: table, _ever_followed: boolean, _latest_seq: integer?, _latest_tick: integer? }
---@alias P2 { _local_account_id: string?, _local_entity_id: integer?, _local_player: table, _render_tick: number? }
---@alias P3 { _local_player_present: boolean, _prev: table?, _curr: table?, _ring: table[], _ring_head: integer, _ring_count: integer }
---@alias P4 { _view_backing: table, _view: table, _snakes_backing: table, _pickups_backing: table }
---@alias P5 { _out_snakes: table[], _out_pickups: table[], _out_snake_count: integer, _out_pickup_count: integer, _extrap_ticks: number }
---@alias P6 { _predictor: ClientLocalPredictor, _since_last_snap_s: number, _jitter_ticks: number, _target_delay_ticks: number, _has_timed_snap: boolean }
---@alias P7 { _consumed_pickups: table<integer, integer>, _death_backing: table, _opt_held_skill: string?, _opt_held_skill_eid: integer?, _opt_held_skill_tick: integer }
---@class ClientArenaProjection: P1, P2, P3, P4, P5, P6, P7
local Projection = {}
Projection.__index = Projection
Projection.ERRORS = { STALE_SNAPSHOT = "stale_snapshot" }

function Projection:_sample(delta_seconds)
  local current, view, render_tick, alpha = self._curr, self._view_backing, self._render_tick, 1
  local extrap_ticks = self._extrap_ticks or 0
  local valid_dt = is_valid_dt(delta_seconds)
  if valid_dt then
    self._since_last_snap_s = self._since_last_snap_s + delta_seconds
    self._predictor:advance(delta_seconds)
  end
  if current == nil then
    render_tick, view.latest_tick, view.local_entity_id, view.local_player = nil, nil, nil, nil
    self._extrap_ticks = 0.0
  else
    render_tick = render_tick or current.tick
    local previous = self._prev
    if valid_dt then
      local dt_ticks = delta_seconds * TICK_RATE
      if self._has_timed_snap and self._ring_count >= 2 then
        -- 收到带时间间隔的连续快照后，无论有无抖动始终向 target_delay_ticks 做轻柔时钟调速，
        -- 避免稳态锁死在半插值半外推极限环；离线不推进时间的单测则保留纯线性插值。
        local desired_tick = current.tick - self._target_delay_ticks
        local rate = clamp(1 + (desired_tick - render_tick) * CLOCK_CATCHUP_GAIN, CLOCK_RATE_MIN, CLOCK_RATE_MAX)
        dt_ticks = dt_ticks * rate
      end
      if render_tick < current.tick then
        local gap = current.tick - render_tick
        if dt_ticks <= gap then
          render_tick = render_tick + dt_ticks
          extrap_ticks = 0.0
        else
          render_tick = current.tick
          local max_ext = previous == nil and FIRST_PACKET_EXTRAP_MAX_TICKS or LATE_EXTRAP_MAX_TICKS
          extrap_ticks = clamp(extrap_ticks + (dt_ticks - gap), 0.0, max_ext)
        end
        self._render_tick = render_tick
      else
        local max_ext = previous == nil and FIRST_PACKET_EXTRAP_MAX_TICKS or LATE_EXTRAP_MAX_TICKS
        extrap_ticks = clamp(extrap_ticks + dt_ticks, 0.0, max_ext)
      end
      self._extrap_ticks = extrap_ticks
    end
    local from_slot, to_slot = find_bracket(self, render_tick)
    if from_slot ~= nil and to_slot ~= nil and to_slot.tick > from_slot.tick then
      alpha = clamp((render_tick - from_slot.tick) / (to_slot.tick - from_slot.tick), 0, 1)
    end
    view.latest_tick, view.local_entity_id = current.tick, self._local_entity_id
    view.local_player = self._local_player_present and self._local_player.view or nil
    view.render_tick, view.alpha = render_tick, alpha
    local active_to = to_slot or current
    local active_extrap = (active_to == current) and extrap_ticks or 0
    local span_ticks = (from_slot ~= nil and active_to ~= nil) and (active_to.tick - from_slot.tick) or 0
    local snake_count = sync_out_list(
      self._out_snakes, self._snakes_backing, current.snakes,
      from_slot ~= nil and from_slot.snake_by_id or nil,
      active_to ~= current and active_to.snake_by_id or nil,
      self._out_snake_count, alpha, active_extrap, true,
      self._predictor, self._local_entity_id, span_ticks, self._has_timed_snap,
      nil, current.tick, self._opt_held_skill, self._opt_held_skill_eid, self._opt_held_skill_tick
    )
    self._out_snake_count = snake_count
    self._out_pickup_count = sync_out_list(
      self._out_pickups, self._pickups_backing, current.pickups,
      from_slot ~= nil and from_slot.pickup_by_id or nil,
      active_to ~= current and active_to.pickup_by_id or nil,
      self._out_pickup_count, alpha, 0, false,
      nil, nil, 0, false, self._consumed_pickups, current.tick
    )
  end
  if current == nil then
    view.render_tick, view.alpha = render_tick, alpha
    self._out_snake_count = sync_out_list(
      self._out_snakes, self._snakes_backing, EMPTY, nil, nil, self._out_snake_count, alpha, 0, true, nil, nil
    )
    self._out_pickup_count = sync_out_list(
      self._out_pickups, self._pickups_backing, EMPTY, nil, nil, self._out_pickup_count, alpha, 0, false, nil, nil
    )
  end
  local snake_count = self._out_snake_count
  ---@type any
  local local_snake, local_entity_id, cam = nil, view.local_entity_id, self._cam_backing
  if local_entity_id ~= nil then
    for i = 1, snake_count do
      if self._snakes_backing[i].entity_id == local_entity_id then
        local_snake = self._snakes_backing[i]
        break
      end
    end
  end
  if local_snake ~= nil then
    local size_scale = Formulas.effectiveSizePercent(
      local_snake.attributes.size_tier, 0, local_snake.buffs.giantize_ticks > 0
    ) / 100
    local clamped = (type(size_scale) ~= "number" or size_scale ~= size_scale
      or size_scale == math.huge or size_scale < 1) and 1 or size_scale
    local target_dist = BASE_DISTANCE_M * (1 + (clamped - 1) * SIZE_DISTANCE_GAIN)
    cam.entity_id, cam.x_m, cam.y_m, cam.size_scale, cam.has_target =
      local_entity_id, local_snake.x_m, local_snake.y_m, size_scale, true
    cam.target_distance_m = target_dist
    if not self._ever_followed then self._ever_followed, cam.distance_m = true, target_dist end
    local steer = self._steer_backing
    local has_in, desired_h, delta_h = self._predictor:steer_feedback()
    steer.has_input = has_in
    steer.desired_heading_rad = has_in and desired_h or local_snake.heading_rad
    steer.turn_lead_rad = has_in and clamp(delta_h, -0.35, 0.35) or 0
    -- 动态 TTC 危险预警：本地非无敌蛇前方 0.30s 锥形内出现非无敌敌蛇头/身时激活警戒态（纯标量零分配）。
    local danger_active, min_ttc = false, DANGER_TTC_WINDOW_S
    local lb = local_snake.buffs
    local local_invuln = (lb.golden_bell_ticks or 0) > 0 or (lb.protection_ticks or 0) > 0
    if not local_invuln and snake_count > 1 then
      local la = local_snake.attributes
      local v_mps = Formulas.effectiveSpeedMps(
        la.speed_tier or 0, 0, (lb.speed_boots_ticks or 0) > 0, lb.mud_slowed == true, false
      )
      local r_local = Formulas.effectiveDiameterM(la.size_tier or 0, 0, (lb.giantize_ticks or 0) > 0) * 0.5
      local lx, ly, lh = local_snake.x_m, local_snake.y_m, local_snake.heading_rad or 0
      local fx, fy = math.cos(lh), math.sin(lh)
      local lookahead_m = v_mps * DANGER_TTC_WINDOW_S
      local inv_v = v_mps > 1 and (1 / v_mps) or 1
      for i = 1, snake_count do
        local other = self._snakes_backing[i]
        if other.entity_id ~= local_entity_id then
          local ob = other.buffs
          if (ob.golden_bell_ticks or 0) <= 0 and (ob.protection_ticks or 0) <= 0 then
            local oa = other.attributes
            local r_other = Formulas.effectiveDiameterM(oa.size_tier or 0, 0, (ob.giantize_ticks or 0) > 0) * 0.5
            local r_sum = r_local + r_other
            local max_fwd, max_lat = lookahead_m + r_sum, r_sum + DANGER_LATERAL_MARGIN_M
            -- 检查敌方蛇头与蛇身节
            local dx, dy = other.x_m - lx, other.y_m - ly
            local fwd = dx * fx + dy * fy
            if fwd > 0 and fwd <= max_fwd then
              local lat = math.abs(dx * fy - dy * fx)
              if lat <= max_lat then
                local ttc = (fwd - r_sum) * inv_v
                if ttc < 0 then ttc = 0 end
                if ttc <= min_ttc then danger_active, min_ttc = true, ttc end
              end
            end
            local osegs = other.segments
            for j = 1, #osegs do
              local sg = osegs[j]
              local sdx, sdy = sg.x_m - lx, sg.y_m - ly
              local sfwd = sdx * fx + sdy * fy
              if sfwd > 0 and sfwd <= max_fwd then
                local slat = math.abs(sdx * fy - sdy * fx)
                if slat <= max_lat then
                  local ttc = (sfwd - r_sum) * inv_v
                  if ttc < 0 then ttc = 0 end
                  if ttc <= min_ttc then danger_active, min_ttc = true, ttc end
                end
              end
            end
          end
        end
      end
    end
    steer.danger_active = danger_active
    steer.danger_ttc_s = danger_active and min_ttc or 0
  else
    cam.has_target, cam.entity_id = false, nil
    local steer = self._steer_backing
    steer.has_input, steer.desired_heading_rad, steer.turn_lead_rad = false, 0, 0
    steer.danger_active, steer.danger_ttc_s = false, 0
  end
  if is_valid_dt(delta_seconds) then
    local target, cur = cam.target_distance_m, cam.distance_m
    local next_d = cur + (target - cur) * (1 - math.exp(-DISTANCE_SMOOTHING_RATE_PER_S * delta_seconds))
    cam.distance_m = math.abs(target - next_d) < SNAP_EPSILON_M and target or next_d
  end
  return render_tick or 0
end

---@param options table?
---@return ClientArenaProjection
function Projection.new(options)
  options = options or {}
  local shop_b, shop_items = {}, {}
  for i = 1, #UPGRADE_KEYS do
    local key, item_b = UPGRADE_KEYS[i], {}
    shop_items[key], shop_b[key] = item_b, ro(item_b)
  end
  local lp_b, upg_b, modes_b, rev_b, snakes_b, pickups_b = {}, {}, {}, {}, {}, {}
  lp_b.upgrades = ro(upg_b)
  local cam_b = {
    pitch_deg = PITCH_DEG, x_m = 0, y_m = 0, distance_m = BASE_DISTANCE_M,
    target_distance_m = BASE_DISTANCE_M, size_scale = 1, has_target = false, entity_id = nil,
  }
  local steer_b = {
    has_input = false, desired_heading_rad = 0, turn_lead_rad = 0,
    danger_active = false, danger_ttc_s = 0,
  }
  local death_b = { active = false, cause = nil, killer_id = nil, x_m = 0, y_m = 0, tick = 0 }
  local view_b = {
    alpha = 1, snakes = ro(snakes_b), pickups = ro(pickups_b), camera = ro(cam_b),
    local_steer = ro(steer_b), local_death = ro(death_b),
  }
  local ring = {}
  for i = 1, RING_CAPACITY do
    ring[i] = { tick = 0, seq = 0, snakes = EMPTY, pickups = EMPTY, snake_by_id = {}, pickup_by_id = {} }
  end
  local self = setmetatable({
    _cam_backing = cam_b, _steer_backing = steer_b, _death_backing = death_b,
    _consumed_pickups = {}, _opt_held_skill = nil, _opt_held_skill_eid = nil, _opt_held_skill_tick = 0,
    _ever_followed = false, _local_account_id = options.local_account_id,
    _local_player_present = false, _out_snakes = {}, _out_pickups = {}, _out_snake_count = 0, _out_pickup_count = 0,
    _extrap_ticks = 0.0, _ring = ring, _ring_head = 1, _ring_count = 0,
    _predictor = LocalPredictor.new(), _since_last_snap_s = 0.0, _jitter_ticks = 0.0,
    _target_delay_ticks = SNAP_INTERVAL_TICKS + 0.0, _has_timed_snap = false,
    _local_player = {
      backing = lp_b, view = ro(lp_b), upgrades_backing = upg_b, shop_item_backings = shop_items,
      shop = ro(shop_b), revive_backing = rev_b, revive = ro(rev_b),
      modes_backing = modes_b, modes = ro(modes_b), mode_count = 0,
    },
    _view_backing = view_b, _view = ro(view_b), _snakes_backing = snakes_b, _pickups_backing = pickups_b,
  }, Projection)
  self:_sample(0)
  return self
end

---@param message table
---@return boolean, string?, table?
function Projection:receive_message(message)
  local normalized, error_code = Protocol.validate_message(message)
  if normalized == nil then return false, error_code end
  return self:receive_normalized_message(normalized)
end

---@param msg table
---@return boolean, string?, table?
function Projection:receive_normalized_message(msg)
  if type(msg) ~= "table" then return false, ERRORS.INVALID_PAYLOAD end
  if msg.channel ~= Protocol.CHANNELS.SNAPSHOT then return false, ERRORS.CHANNEL_MISMATCH end
  if msg.type ~= Protocol.MESSAGE_TYPES.SNAPSHOT then return false, ERRORS.INVALID_PAYLOAD end
  if (self._latest_seq ~= nil and msg.seq <= self._latest_seq)
    or (self._latest_tick ~= nil and msg.tick <= self._latest_tick)
  then
    return false, Projection.ERRORS.STALE_SNAPSHOT
  end
  local current = self._curr
  local slot_idx
  if self._ring_count < RING_CAPACITY then
    slot_idx = ((self._ring_head - 1 + self._ring_count) % RING_CAPACITY) + 1
    self._ring_count = self._ring_count + 1
  else
    slot_idx = self._ring_head
    self._ring_head = self._ring_head < RING_CAPACITY and (self._ring_head + 1) or 1
  end
  local target = assert(self._ring[slot_idx])
  target.tick, target.seq, target.snakes, target.pickups = msg.tick, msg.seq, msg.snakes, msg.pickups
  if current then current.placed = nil end
  target.placed = msg.placed
  index_by_id(msg.snakes, target.snake_by_id)
  index_by_id(msg.pickups, target.pickup_by_id)
  if current == nil then
    self._curr, self._render_tick, self._extrap_ticks = target, msg.tick, 0.0
    self._since_last_snap_s, self._jitter_ticks = 0.0, 0.0
  else
    local tick_delta = msg.tick - current.tick
    if self._since_last_snap_s > 0 and tick_delta > 0 then
      self._has_timed_snap = true
      local arrival_err = math.abs(self._since_last_snap_s * TICK_RATE - tick_delta)
      local clamped_err = math.min(arrival_err, JITTER_MAX_TICKS)
      self._jitter_ticks = self._jitter_ticks * 0.8 + clamped_err * 0.2
      local base_delay = math.min(math.max(SNAP_INTERVAL_TICKS, tick_delta), MAX_BUFFER_DELAY_TICKS)
      self._target_delay_ticks = clamp(base_delay + self._jitter_ticks * 1.25, base_delay, MAX_BUFFER_DELAY_TICKS)
    end
    self._since_last_snap_s = 0.0
    local oldest = assert(ring_slot(self, 0))
    -- 仅首包 Dead Reckoning 接续第二包时保留已外推位点避免倒退，稳态下由时钟调速维护完整插值区间。
    local next_rt = self._prev == nil and (self._render_tick + (self._extrap_ticks or 0.0)) or self._render_tick
    local min_rt = self._jitter_ticks > 0.05 and oldest.tick or current.tick
    self._prev, self._curr, self._render_tick, self._extrap_ticks =
      current, target, clamp(next_rt, min_rt, target.tick), 0.0
  end
  local has_local = msg.local_player ~= nil
  if has_local or self._local_player_present then sync_local_player(self._local_player, msg.local_player) end
  self._local_player_present, self._latest_seq, self._latest_tick = has_local, msg.seq, msg.tick
  update_local_entity_id(self)
  local auth_local = find_snake_by_eid(msg.snakes, self._local_entity_id)
  if auth_local ~= nil and self._death_backing.active then
    self._death_backing.active = false
  end
  if self._opt_held_skill ~= nil and msg.tick >= self._opt_held_skill_tick then
    self._opt_held_skill, self._opt_held_skill_eid, self._opt_held_skill_tick = nil, nil, 0
  end
  for pid, ctick in pairs(self._consumed_pickups) do
    if ctick <= msg.tick then self._consumed_pickups[pid] = nil end
  end
  local ack_seq = has_local and msg.local_player.last_input_seq or nil
  self._predictor:reconcile(msg.tick, auth_local, ack_seq)
  self:_sample(0)
  return true, nil, msg
end

-- 消费 30Hz 实时 PICKUP 事件：仅对当前视野内存在的拾取物即时隐藏，忽略视野外 NPC 拾取避免全量重采样。
---@param pickup_id integer?
---@param tick integer?
---@param defer_sample boolean?
---@return boolean
function Projection:mark_pickup_consumed(pickup_id, tick, defer_sample)
  if pickup_id == nil then return false end
  local curr = self._curr
  if curr == nil or curr.pickup_by_id[pickup_id] == nil then return false end
  local cur_tick = self._latest_tick or 0
  local exp_tick = tick ~= nil and tick or (cur_tick + 1)
  if exp_tick <= cur_tick then exp_tick = cur_tick + 1 end
  local existing = self._consumed_pickups[pickup_id]
  if existing ~= nil and existing >= exp_tick then return false end
  self._consumed_pickups[pickup_id] = exp_tick
  if not defer_sample then self:_sample(0) end
  return true
end

---@param entity_id integer?
---@param skill string?
---@param tick integer?
---@param defer_sample boolean?
---@return boolean
function Projection:note_local_pickup_skill(entity_id, skill, tick, defer_sample)
  if entity_id == nil or entity_id ~= self._local_entity_id or skill == nil then return false end
  local cur_tick = self._latest_tick or 0
  local exp_tick = tick ~= nil and tick or (cur_tick + 1)
  if exp_tick <= cur_tick then exp_tick = cur_tick + 1 end
  self._opt_held_skill, self._opt_held_skill_eid, self._opt_held_skill_tick = skill, entity_id, exp_tick
  if not defer_sample then self:_sample(0) end
  return true
end

function Projection:note_local_skill_cast(entity_id)
  if entity_id ~= nil and entity_id == self._opt_held_skill_eid then
    self._opt_held_skill, self._opt_held_skill_eid, self._opt_held_skill_tick = nil, nil, 0
  end
end

function Projection:record_local_death(cause, killer_id, x_m, y_m, tick)
  local db = self._death_backing
  db.active, db.cause, db.killer_id = true, cause, killer_id
  db.x_m, db.y_m, db.tick = x_m or 0, y_m or 0, tick or (self._latest_tick or 0)
end

---@param dx number
---@param dy number
function Projection:set_local_desired_direction(dx, dy)
  self._predictor:set_desired_direction(dx, dy)
  if self._predictor:is_active() then self:_sample(0) end
end

---@param seq integer
---@param dx number
---@param dy number
function Projection:record_local_input(seq, dx, dy)
  self._predictor:record_input(seq, dx, dy)
  if self._predictor:is_active() then self:_sample(0) end
end

---@return table
function Projection:prediction_stats()
  local ps = self._predictor:stats()
  ps.remote_jitter_ticks = self._jitter_ticks
  ps.remote_buffer_delay_ms = (self._target_delay_ticks / TICK_RATE) * 1000
  return ps
end

---@param delta_seconds number
---@return number
function Projection:advance(delta_seconds)
  return self:_sample(delta_seconds)
end

---@return table
function Projection:view()
  return self._view
end

---@param account_id string?
function Projection:set_local_account_id(account_id)
  self._local_account_id = account_id
  update_local_entity_id(self)
  self:_sample(0)
end

return Projection
