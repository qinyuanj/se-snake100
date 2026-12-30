-- 只读快照与热路径流式快照：公开快照经 Kernel.freeze 递归冻结；广播路径逐行流式序列化并复用缓冲。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local State = require("server.arena.state")

local Config, Attributes, Revive = Kernel.Config, State.Attributes, State.Revive
local READ_ONLY_ERROR_PREFIX = "快照为只读副本，禁止修改字段: "
local CLIP_RADIUS_M = Protocol.SNAPSHOT.CLIP_RADIUS_M
local CLIP_HYSTERESIS_M = Protocol.SNAPSHOT.CLIP_HYSTERESIS_M or 0
local CLIP_EXIT_RADIUS_M = CLIP_RADIUS_M + CLIP_HYSTERESIS_M
local CLIP_RADIUS_SQ = CLIP_RADIUS_M * CLIP_RADIUS_M
local CLIP_EXIT_RADIUS_SQ = CLIP_EXIT_RADIUS_M * CLIP_EXIT_RADIUS_M
-- 裁剪圆心瞬移超过该阈值（如出生/复活切点）时重置 AOI 迟滞表，避免旧视野残余实体跨区滞留。
local AOI_RESET_JUMP_SQ = 20 * 20
local DROP_POOL, SCALPEL_SLASH = Protocol.PICKUP_POOLS.DROP, Protocol.EFFECT_KINDS.SCALPEL_SLASH
local PATH_MARGIN_M = Config.SNAKE.BASE_FOLLOW_SPACING_M
local UPGRADE_KEYS = {
  Protocol.UPGRADES.SNAKE_BODY, Protocol.UPGRADES.SPEED, Protocol.UPGRADES.SIZE,
  Protocol.UPGRADES.MAGNET, Protocol.UPGRADES.REVIVE_TIME_CARD,
}

local Snapshot = {}

local function fill_snake_fields(target, snake)
  target.entity_id, target.kind, target.account_id = snake.entity_id, snake.kind, snake.account_id
  target.color_index, target.x_m, target.y_m = snake.color_index, snake.x_m, snake.y_m
  target.heading_rad, target.score, target.held_skill, target.leaving =
    snake.heading_rad, snake.score, snake.held_skill, snake.leaving
  target.skill_cast_seq = snake.skill_cast_seq
  local attrs, counts, buffs = target.attributes, target.stat_pickup_counts, target.buffs
  attrs.speed_tier, attrs.size_tier, attrs.magnet_tier =
    Attributes.speed_tier(snake), Attributes.size_tier(snake), Attributes.magnet_tier(snake)
  counts.speed, counts.size, counts.magnet = snake.speed_pickup_count, snake.size_pickup_count, snake.magnet_pickup_count
  buffs.speed_boots_ticks, buffs.giantize_ticks = snake.speed_boots_ticks, snake.giantize_ticks
  buffs.vacuum_ticks, buffs.golden_bell_ticks = snake.vacuum_ticks, snake.golden_bell_ticks
  buffs.protection_ticks, buffs.mud_slowed = snake.protection_ticks, snake.mud_slowed
  buffs.mud_slowed_ticks = snake.mud_slowed_ticks
end

local function fill_pickup_row(row, slot)
  row.entity_id, row.pickup_kind, row.pool = slot.entity_id, slot.pickup_kind, slot.pool
  row.x_m, row.y_m = slot.x_m, slot.y_m
  row.expires_in_ticks = (slot.pool == DROP_POOL and slot.expires_in_ticks > 0) and slot.expires_in_ticks or nil
  local has_cd = slot.cooldown_entity_id ~= 0 and slot.cooldown_ticks > 0
  row.cooldown_entity_id = has_cd and slot.cooldown_entity_id or nil
  row.cooldown_ticks = has_cd and slot.cooldown_ticks or nil
end

local function fill_placed_fields(row, e)
  row.entity_id, row.kind, row.owner_id, row.color_index = e.entity_id, e.kind, e.owner_id, e.color_index
  row.x_m, row.y_m, row.radius_m = e.x_m, e.y_m, e.radius_m
  row.remaining_ticks, row.activation_ticks, row.cooldown_ticks, row.disguise_as =
    e.remaining_ticks, e.activation_ticks, e.cooldown_ticks, e.disguise_as
end

local function fill_projectile_row(row, slot)
  row.entity_id, row.kind, row.owner_id, row.x_m, row.y_m = slot.entity_id, slot.kind, slot.owner_id, slot.x_m, slot.y_m
  row.target_x_m, row.target_y_m = slot.target_x_m, slot.target_y_m
  row.radius_m, row.remaining_ticks = slot.radius_m, slot.remaining_ticks
end

local function fill_effect_row(row, slot)
  row.entity_id, row.kind, row.owner_id, row.x_m, row.y_m = slot.entity_id, slot.kind, slot.owner_id, slot.x_m, slot.y_m
  row.remaining_ticks = slot.remaining_ticks
  if slot.kind == SCALPEL_SLASH then
    row.radius_m = nil
    row.heading_rad, row.length_m, row.width_m = slot.heading_rad, slot.length_m, slot.width_m
  else
    row.radius_m = slot.radius_m
    row.heading_rad, row.length_m, row.width_m = nil, nil, nil
  end
end

local function fill_local_player(target, state, account_id, session, encoder_opt)
  local account = state.account_contexts[account_id]
  local levels, unavailable = account and account.permanent_levels or nil, state.unavailable_products
  target.entity_id, target.account_id = session.entity_id, account_id
  target.gold_beans = account and account.gold_beans or 0
  target.paradise_coins = account and account.paradise_coins or 0
  target.lifetime_revive_count = account and account.lifetime_revive_count or 0
  target.session_revive_count = session.session_revive_count or 0
  target.last_input_seq = session.last_input_seq
  local upgrades_row, shop_row = target.upgrades, target.shop
  for i = 1, #UPGRADE_KEYS do
    local key = UPGRADE_KEYS[i]
    local level, cfg = levels and levels[key] or 0, Config.PERMANENT_UPGRADES[key]
    upgrades_row[key] = level
    local item = shop_row[key]
    if item == nil then
      item = {}
      shop_row[key] = item
    end
    item.level, item.max_level = level, cfg.MAX_LEVELS
    item.price_gold_beans, item.at_max_level, item.unavailable = cfg.PRICE_GOLD_BEANS, level >= cfg.MAX_LEVELS, unavailable[key]
  end
  local waiting = session.revive_waiting
  if waiting == nil then
    target.revive = nil
    return
  end
  local revive_row = encoder_opt ~= nil and target.revive_backing or {}
  revive_row.remaining_ticks = Revive.remaining_ticks(state, session)
  revive_row.total_ticks, revive_row.death_x_m, revive_row.death_y_m =
    waiting.total_ticks, waiting.death_x_m, waiting.death_y_m
  revive_row.death_cause, revive_row.pre_death_segments = waiting.death_cause, waiting.pre_death_segments
  revive_row.pre_death_score, revive_row.pre_death_held_skill = waiting.preserved.score, waiting.preserved.held_skill
  if encoder_opt ~= nil then
    local modes = revive_row.available_modes
    local mode_count = Revive.fill_modes(state, modes)
    for i = mode_count + 1, encoder_opt.local_mode_count do modes[i] = nil end
    encoder_opt.local_mode_count = mode_count
    revive_row.available_modes = modes
  else
    revive_row.available_modes = Revive.available_modes(state)
  end
  target.revive = revive_row
end

function Snapshot.finalize(state) state.snapshot_tick = state.tick end

local function collect_entries(source, require_in_use, fill_fn)
  local result, n = {}, 0
  if source == nil then return result end
  local list, count = require_in_use and source.slots or source, require_in_use and source.capacity or #source
  for i = 1, count do
    local item = list[i]
    if item ~= nil and (not require_in_use or item.in_use) then
      local entry = {}
      fill_fn(entry, item)
      n = n + 1
      result[n] = entry
    end
  end
  return result
end

function Snapshot.create(state, local_account_id)
  local snakes, snake_count = {}, 0
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use then
      local segments, seg_x, seg_y = {}, snake.segment_x_m or {}, snake.segment_y_m or {}
      for s = 1, snake.segment_count do segments[s] = { x_m = seg_x[s], y_m = seg_y[s] } end
      local entry = { segments = segments, attributes = {}, stat_pickup_counts = {}, buffs = {} }
      fill_snake_fields(entry, snake)
      snake_count = snake_count + 1
      snakes[snake_count] = entry
    end
  end
  local snapshot = {
    tick = state.snapshot_tick,
    snakes = snakes,
    pickups = collect_entries(state.pickups, true, fill_pickup_row),
    placed = collect_entries(state.placed, false, fill_placed_fields),
    projectiles = collect_entries(state.projectiles, true, fill_projectile_row),
    effects = collect_entries(state.effects, true, fill_effect_row),
  }
  local session = local_account_id ~= nil and state.sessions[local_account_id] or nil
  if session ~= nil then
    local local_player = { upgrades = {}, shop = {} }
    fill_local_player(local_player, state, local_account_id, session, nil)
    snapshot.local_player = local_player
  end
  return Kernel.freeze(snapshot, READ_ONLY_ERROR_PREFIX)
end

local function within_clip(x_m, y_m, cx, cy, range_sq)
  local dx, dy = x_m - cx, y_m - cy
  return dx * dx + dy * dy <= range_sq
end

local function snake_within_radius(snake, cx, cy, radius_m, radius_sq)
  local dx, dy = snake.x_m - cx, snake.y_m - cy
  local distance_sq = dx * dx + dy * dy
  if distance_sq <= radius_sq then return true end
  local reach_m = radius_m + snake.path_total_length_m + PATH_MARGIN_M
  if distance_sq > reach_m * reach_m then return false end
  local seg_x, seg_y = snake.segment_x_m, snake.segment_y_m
  if seg_x == nil or seg_y == nil then return false end
  for i = 1, snake.segment_count or 0 do
    if within_clip(seg_x[i], seg_y[i], cx, cy, radius_sq) then return true end
  end
  return false
end

local function clear_map(t)
  if t == nil then return end
  for k in pairs(t) do t[k] = nil end
end

local function clear_session_aoi(session)
  clear_map(session.aoi_snakes)
  clear_map(session.aoi_pickups)
  clear_map(session.aoi_placed)
  clear_map(session.aoi_projectiles)
  clear_map(session.aoi_effects)
end

-- 双缓冲乒乓 AOI 迟滞表：只保留当前可见实体 ID，避免单调递增 entity_id 在长局中无限膨胀哈希表。
local function prepare_aoi_state(session, clip_enabled, cx, cy)
  if session == nil or not clip_enabled or CLIP_HYSTERESIS_M <= 0 then
    if session ~= nil and not clip_enabled and session.aoi_center_x ~= nil then
      clear_session_aoi(session)
      session.aoi_center_x, session.aoi_center_y = nil, nil
    end
    return false
  end
  local prev_x, prev_y = session.aoi_center_x, session.aoi_center_y
  if prev_x == nil or prev_y == nil then
    clear_session_aoi(session)
  else
    local dx, dy = cx - prev_x, cy - prev_y
    if dx * dx + dy * dy > AOI_RESET_JUMP_SQ then
      clear_session_aoi(session)
    end
  end
  session.aoi_center_x, session.aoi_center_y = cx, cy
  return true
end

local function resolve_local_and_clip(state, local_account_id)
  if local_account_id == nil then return nil, false, 0, 0 end
  local session = state.sessions[local_account_id]
  ---@type table?
  local local_snake = nil
  if session ~= nil and session.entity_id ~= nil then
    local eid = session.entity_id
    for i = 1, state.snake_capacity do
      local snake = state.snakes[i]
      if snake ~= nil and snake.in_use and snake.entity_id == eid then
        local_snake = snake
        break
      end
    end
  end
  if not Protocol.SNAPSHOT.CLIP_ENABLED then return local_snake, false, 0, 0 end
  if local_snake ~= nil then return local_snake, true, local_snake.x_m, local_snake.y_m end
  local waiting = session and session.revive_waiting or nil
  if waiting ~= nil and waiting.death_x_m ~= nil and waiting.death_y_m ~= nil then
    return nil, true, waiting.death_x_m, waiting.death_y_m
  end
  return nil, false, 0, 0
end

-- 只传标量与静态行/方法引用，避免为每个实体或每次快照创建闭包、临时表。
local function write_entities(
  source, include_extent, row, fill_fn, add_fn, encoder, clip_enabled, cx, cy, aoi_prev, aoi_next
)
  local slots = source.slots
  local list = slots or source
  local remaining = slots and source.capacity - source.free_top or #list
  for i = 1, #list do
    if remaining == 0 then break end
    local entity = list[i]
    if not slots or entity.in_use then
      remaining = remaining - 1
      local eid = entity.entity_id
      local was_visible = aoi_prev ~= nil and aoi_prev[eid] == true
      local base_r = was_visible and CLIP_EXIT_RADIUS_M or CLIP_RADIUS_M
      ---@type number
      local range_sq = was_visible and CLIP_EXIT_RADIUS_SQ or CLIP_RADIUS_SQ
      if include_extent then
        local range_m = base_r + (entity.radius_m or entity.length_m or 0)
        range_sq = range_m * range_m
      end
      if not clip_enabled or within_clip(entity.x_m, entity.y_m, cx, cy, range_sq) then
        if aoi_next ~= nil then aoi_next[eid] = true end
        if not encoder:reuse_row(i, eid) then
          fill_fn(row, entity)
          add_fn(encoder, i)
        end
      end
    end
  end
  if aoi_prev ~= nil then clear_map(aoi_prev) end
end

function Snapshot.write_wire(state, seq, local_account_id, encoder)
  local snapshot_identity = #state.session_order > 1 and state.snapshot_identity or nil
  encoder:begin(seq, state.snapshot_tick, snapshot_identity)
  local local_snake, clip_enabled, cx, cy = resolve_local_and_clip(state, local_account_id)
  local session = local_account_id ~= nil and state.sessions[local_account_id] or nil
  local use_aoi = prepare_aoi_state(session, clip_enabled, cx, cy)
  local aoi_snakes_prev = use_aoi and session.aoi_snakes or nil
  local aoi_snakes_next = use_aoi and session.aoi_snakes_next or nil
  local snakes, row = state.snakes, encoder.snake_row
  for i = 1, state.snake_capacity do
    local snake = snakes[i]
    if snake ~= nil and snake.in_use then
      local visible = not clip_enabled or snake == local_snake
      if not visible then
        local was_vis = aoi_snakes_prev ~= nil and aoi_snakes_prev[snake.entity_id] == true
        visible = snake_within_radius(
          snake, cx, cy,
          was_vis and CLIP_EXIT_RADIUS_M or CLIP_RADIUS_M,
          was_vis and CLIP_EXIT_RADIUS_SQ or CLIP_RADIUS_SQ
        )
      end
      if visible then
        if aoi_snakes_next ~= nil then aoi_snakes_next[snake.entity_id] = true end
        if not encoder:reuse_row(i, snake.entity_id) then
          local seg_count, segments = snake.segment_count or 0, row.segments
          local pool = encoder.snake_segment_pool
          for s = seg_count + 1, #segments do segments[s] = nil end
          local seg_x, seg_y = snake.segment_x_m, snake.segment_y_m
          for s = 1, seg_count do
            local segment = pool[s]
            if segment == nil then
              segment = { x_m = 0, y_m = 0 }
              pool[s] = segment
            end
            segment.x_m, segment.y_m = seg_x[s], seg_y[s]
            segments[s] = segment
          end
          fill_snake_fields(row, snake)
          encoder:add_snake(i)
        end
      end
    end
  end
  if use_aoi and session ~= nil then
    clear_map(aoi_snakes_prev)
    session.aoi_snakes, session.aoi_snakes_next = aoi_snakes_next, aoi_snakes_prev
  end
  encoder:end_snakes()
  write_entities(
    state.pickups, false, encoder.pickup_row, fill_pickup_row, encoder.add_pickup,
    encoder, clip_enabled, cx, cy, use_aoi and session.aoi_pickups or nil, use_aoi and session.aoi_pickups_next or nil
  )
  if use_aoi and session ~= nil then session.aoi_pickups, session.aoi_pickups_next = session.aoi_pickups_next, session.aoi_pickups end
  encoder:end_pickups()
  write_entities(
    state.placed, true, encoder.placed_row, fill_placed_fields, encoder.add_placed,
    encoder, clip_enabled, cx, cy, use_aoi and session.aoi_placed or nil, use_aoi and session.aoi_placed_next or nil
  )
  if use_aoi and session ~= nil then session.aoi_placed, session.aoi_placed_next = session.aoi_placed_next, session.aoi_placed end
  encoder:end_placed()
  write_entities(
    state.projectiles, true, encoder.projectile_row, fill_projectile_row, encoder.add_projectile,
    encoder, clip_enabled, cx, cy, use_aoi and session.aoi_projectiles or nil, use_aoi and session.aoi_projectiles_next or nil
  )
  if use_aoi and session ~= nil then session.aoi_projectiles, session.aoi_projectiles_next = session.aoi_projectiles_next, session.aoi_projectiles end
  encoder:end_projectiles()
  write_entities(
    state.effects, true, encoder.effect_row, fill_effect_row, encoder.add_effect,
    encoder, clip_enabled, cx, cy, use_aoi and session.aoi_effects or nil, use_aoi and session.aoi_effects_next or nil
  )
  if use_aoi and session ~= nil then session.aoi_effects, session.aoi_effects_next = session.aoi_effects_next, session.aoi_effects end
  encoder:end_effects()
  if session ~= nil then
    fill_local_player(encoder.local_player_row, state, local_account_id, session, encoder)
    encoder:add_local_player()
  end
  return encoder:finish()
end

return Snapshot
