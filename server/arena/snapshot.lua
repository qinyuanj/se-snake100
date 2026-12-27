-- 只读快照与热路径流式快照：公开快照返回递归冻结副本；广播路径逐行流式序列化并复用缓冲。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Revive = require("server.arena.revive")
local Attributes = require("server.arena.attributes")

local Config = Kernel.Config

local READ_ONLY_ERROR_PREFIX = "快照为只读副本，禁止修改字段: "
local CLIP_RADIUS_M = Protocol.SNAPSHOT.CLIP_RADIUS_M
local CLIP_RADIUS_SQ = CLIP_RADIUS_M * CLIP_RADIUS_M
local PATH_MARGIN_M = Config.SNAKE.BASE_FOLLOW_SPACING_M

local Snapshot = {}

local function freeze_copy(value)
  if type(value) ~= "table" then
    return value
  end
  local backing = {}
  for key, item in pairs(value) do
    backing[key] = freeze_copy(item)
  end
  return setmetatable({}, {
    __index = backing,
    __newindex = function(_, key)
      error(READ_ONLY_ERROR_PREFIX .. tostring(key), 2)
    end,
    __len = function()
      return #backing
    end,
    __pairs = function()
      return function(_, key)
        return next(backing, key)
      end, nil, nil
    end,
    __metatable = false,
  })
end

local function fill_snake_scalars(target, snake)
  target.entity_id = snake.entity_id
  target.kind = snake.kind
  target.account_id = snake.account_id
  target.color_index = snake.color_index
  target.x_m = snake.x_m
  target.y_m = snake.y_m
  target.heading_rad = snake.heading_rad
  target.score = snake.score
  target.held_skill = snake.held_skill
  target.leaving = snake.leaving
end

local function fill_snake_stats(target, snake)
  local attributes = target.attributes
  attributes.speed_tier = Attributes.speed_tier(snake)
  attributes.size_tier = Attributes.size_tier(snake)
  attributes.magnet_tier = Attributes.magnet_tier(snake)
  local counts = target.stat_pickup_counts
  counts.speed = snake.speed_pickup_count
  counts.size = snake.size_pickup_count
  counts.magnet = snake.magnet_pickup_count
  local buffs = target.buffs
  buffs.speed_boots_ticks = snake.speed_boots_ticks
  buffs.giantize_ticks = snake.giantize_ticks
  buffs.vacuum_ticks = snake.vacuum_ticks
  buffs.golden_bell_ticks = snake.golden_bell_ticks
  buffs.protection_ticks = snake.protection_ticks
  buffs.mud_slowed = snake.mud_slowed
end

local function fill_placed_fields(target, entity)
  target.entity_id = entity.entity_id
  target.kind = entity.kind
  target.owner_id = entity.owner_id
  target.color_index = entity.color_index
  target.x_m = entity.x_m
  target.y_m = entity.y_m
  target.radius_m = entity.radius_m
  target.remaining_ticks = entity.remaining_ticks
  target.activation_ticks = entity.activation_ticks
  target.cooldown_ticks = entity.cooldown_ticks
  target.disguise_as = entity.disguise_as
end

---@param state SimulationState
function Snapshot.finalize(state)
  state.snapshot_tick = state.tick
end

local function build_snake_entry(snake)
  local segments = {}
  local segment_x_m = snake.segment_x_m or {}
  local segment_y_m = snake.segment_y_m or {}
  for segment_index = 1, snake.segment_count do
    segments[segment_index] = {
      x_m = segment_x_m[segment_index],
      y_m = segment_y_m[segment_index],
    }
  end
  local entry = {
    segments = segments,
    attributes = {},
    stat_pickup_counts = {},
    buffs = {},
  }
  fill_snake_scalars(entry, snake)
  fill_snake_stats(entry, snake)
  return entry
end

---@param state SimulationState
---@param local_account_id string?
---@return table
function Snapshot.create(state, local_account_id)
  local snakes = {}
  local snake_count = 0
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use then
      snake_count = snake_count + 1
      snakes[snake_count] = build_snake_entry(snake)
    end
  end

  local placed = {}
  local placed_count = 0
  local source_placed = state.placed
  if source_placed ~= nil then
    for i = 1, #source_placed do
      local entity = source_placed[i]
      if entity ~= nil then
        local placed_entry = {}
        fill_placed_fields(placed_entry, entity)
        placed_count = placed_count + 1
        placed[placed_count] = placed_entry
      end
    end
  end

  local snapshot = {
    tick = state.snapshot_tick,
    snakes = snakes,
    pickups = state.pickups:snapshot(),
    placed = placed,
    projectiles = state.projectiles:snapshot(),
    effects = state.effects:snapshot(),
  }
  if local_account_id ~= nil then
    local session = state.sessions[local_account_id]
    local local_player = Revive.build_local_player(state, local_account_id, session)
    if local_player ~= nil then
      snapshot.local_player = local_player
    end
  end
  return freeze_copy(snapshot)
end

local function snake_within_radius(snake, center_x_m, center_y_m)
  local dx_m = snake.x_m - center_x_m
  local dy_m = snake.y_m - center_y_m
  local head_distance_sq = dx_m * dx_m + dy_m * dy_m
  if head_distance_sq <= CLIP_RADIUS_SQ then
    return true
  end
  local reach_m = CLIP_RADIUS_M + snake.path_total_length_m + PATH_MARGIN_M
  if head_distance_sq > reach_m * reach_m then
    return false
  end
  local segment_count = snake.segment_count or 0
  local segment_x_m = snake.segment_x_m
  local segment_y_m = snake.segment_y_m
  if segment_x_m == nil or segment_y_m == nil then
    return false
  end
  for i = 1, segment_count do
    local segment_dx_m = segment_x_m[i] - center_x_m
    local segment_dy_m = segment_y_m[i] - center_y_m
    if segment_dx_m * segment_dx_m + segment_dy_m * segment_dy_m <= CLIP_RADIUS_SQ then
      return true
    end
  end
  return false
end

local function find_local_snake(state, local_account_id)
  local session = state.sessions[local_account_id]
  if session == nil or session.entity_id == nil then
    return nil
  end
  local entity_id = session.entity_id
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use and snake.entity_id == entity_id then
      return snake
    end
  end
  return nil
end

local function resolve_clip_center(state, local_account_id, local_snake)
  local clip_enabled = Protocol.SNAPSHOT.CLIP_ENABLED and local_account_id ~= nil
  if local_snake ~= nil then
    return clip_enabled, local_snake.x_m, local_snake.y_m
  end
  if clip_enabled then
    local session = state.sessions[local_account_id]
    local waiting = session ~= nil and session.revive_waiting or nil
    if waiting ~= nil and waiting.death_x_m ~= nil and waiting.death_y_m ~= nil then
      return true, waiting.death_x_m, waiting.death_y_m
    end
  end
  return false, 0, 0
end

local function fill_snake_row(encoder, snake)
  local row = encoder.snake_row
  fill_snake_scalars(row, snake)
  local segment_count = snake.segment_count or 0
  local segments = row.segments
  local segment_pool = encoder.snake_segment_pool
  for i = segment_count + 1, #segments do
    segments[i] = nil
  end
  local segment_x_m = snake.segment_x_m
  local segment_y_m = snake.segment_y_m
  for i = 1, segment_count do
    local segment = segment_pool[i]
    if segment == nil then
      segment = { x_m = 0, y_m = 0 }
      segment_pool[i] = segment
    end
    segment.x_m = segment_x_m[i]
    segment.y_m = segment_y_m[i]
    segments[i] = segment
  end
  fill_snake_stats(row, snake)
end

local function write_pickup_entry(encoder, index, slot)
  local row = encoder.pickup_row
  row.entity_id = slot.entity_id
  row.pickup_kind = slot.pickup_kind
  row.x_m = slot.x_m
  row.y_m = slot.y_m
  row.pool = slot.pool
  if slot.pool == Protocol.PICKUP_POOLS.DROP and slot.expires_in_ticks > 0 then
    row.expires_in_ticks = slot.expires_in_ticks
  else
    row.expires_in_ticks = nil
  end
  if slot.cooldown_entity_id ~= 0 and slot.cooldown_ticks > 0 then
    row.cooldown_entity_id = slot.cooldown_entity_id
    row.cooldown_ticks = slot.cooldown_ticks
  else
    row.cooldown_entity_id = nil
    row.cooldown_ticks = nil
  end
  encoder:add_pickup(index)
end

local function write_placed_entry(encoder, index, entity)
  fill_placed_fields(encoder.placed_row, entity)
  encoder:add_placed(index)
end

local function fill_entity_pos_fields(row, entity)
  row.entity_id = entity.entity_id
  row.kind = entity.kind
  row.owner_id = entity.owner_id
  row.x_m = entity.x_m
  row.y_m = entity.y_m
end

local function write_projectile_entry(encoder, index, slot)
  local row = encoder.projectile_row
  fill_entity_pos_fields(row, slot)
  row.target_x_m = slot.target_x_m
  row.target_y_m = slot.target_y_m
  row.radius_m = slot.radius_m
  row.remaining_ticks = slot.remaining_ticks
  encoder:add_projectile(index)
end

local function write_effect_entry(encoder, index, slot)
  local row = encoder.effect_row
  fill_entity_pos_fields(row, slot)
  row.radius_m = slot.radius_m
  row.heading_rad = slot.heading_rad
  row.length_m = slot.length_m
  row.width_m = slot.width_m
  row.remaining_ticks = slot.remaining_ticks
  encoder:add_effect(index)
end

-- 只传标量与模块级函数引用，避免为每个实体或每次快照创建闭包、临时表。
local function write_entities(
  source, include_extent, write_entry, encoder, clip_enabled, center_x_m, center_y_m
)
  local slots = source.slots
  local list = slots or source
  local remaining = slots and source.capacity - source.free_top or #list
  for i = 1, #list do
    if remaining == 0 then
      break
    end
    local entity = list[i]
    if not slots or entity.in_use then
      remaining = remaining - 1
      local range_sq = CLIP_RADIUS_SQ
      if include_extent then
        local range_m = CLIP_RADIUS_M + (entity.radius_m or entity.length_m or 0)
        range_sq = range_m * range_m
      end
      local dx_m = entity.x_m - center_x_m
      local dy_m = entity.y_m - center_y_m
      if (not clip_enabled or dx_m * dx_m + dy_m * dy_m <= range_sq)
        and not encoder:reuse_row(i, entity.entity_id)
      then
        write_entry(encoder, i, entity)
      end
    end
  end
end

local function fill_shop_item(item_row, level, max_level, price_gold_beans)
  item_row.level = level
  item_row.max_level = max_level
  item_row.price_gold_beans = price_gold_beans
  item_row.at_max_level = level >= max_level
end

local function fill_upgrade_row(levels, upgrades_row, shop_row, key, unavailable)
  local level = levels ~= nil and levels[key] or 0
  upgrades_row[key] = level
  local cfg = Config.PERMANENT_UPGRADES[key]
  fill_shop_item(shop_row[key], level, cfg.MAX_LEVELS, cfg.PRICE_GOLD_BEANS)
  shop_row[key].unavailable = unavailable[key]
end

local function fill_local_player_row(encoder, state, account_id, session)
  local row = encoder.local_player_row
  local account = state.account_contexts[account_id]
  local levels = account ~= nil and account.permanent_levels or nil
  row.entity_id = session.entity_id
  row.account_id = account_id
  row.gold_beans = account ~= nil and account.gold_beans or 0
  row.paradise_coins = account ~= nil and account.paradise_coins or 0
  row.lifetime_revive_count = account ~= nil and account.lifetime_revive_count or 0
  row.session_revive_count = session.session_revive_count or 0
  local upgrades_row = row.upgrades
  local shop_row = row.shop
  local unavailable = state.unavailable_products
  fill_upgrade_row(levels, upgrades_row, shop_row, Protocol.UPGRADES.SNAKE_BODY, unavailable)
  fill_upgrade_row(levels, upgrades_row, shop_row, Protocol.UPGRADES.SPEED, unavailable)
  fill_upgrade_row(levels, upgrades_row, shop_row, Protocol.UPGRADES.SIZE, unavailable)
  fill_upgrade_row(levels, upgrades_row, shop_row, Protocol.UPGRADES.MAGNET, unavailable)
  fill_upgrade_row(levels, upgrades_row, shop_row, Protocol.UPGRADES.REVIVE_TIME_CARD, unavailable)
  local waiting = session.revive_waiting
  local revive_row = row.revive_backing
  if waiting ~= nil then
    revive_row.remaining_ticks = Revive.remaining_ticks(state, session)
    revive_row.total_ticks = waiting.total_ticks
    revive_row.death_x_m = waiting.death_x_m
    revive_row.death_y_m = waiting.death_y_m
    local modes = revive_row.available_modes
    local mode_count = Revive.fill_modes(state, modes)
    for i = mode_count + 1, encoder.local_mode_count do
      modes[i] = nil
    end
    encoder.local_mode_count = mode_count
    revive_row.available_modes = modes
    row.revive = revive_row
  else
    row.revive = nil
  end
end

---@param state SimulationState
---@param seq integer
---@param local_account_id string?
---@param encoder table
---@return string
function Snapshot.write_wire(state, seq, local_account_id, encoder)
  local snapshot_identity = #state.session_order > 1 and state.snapshot_identity or nil
  encoder:begin(seq, state.snapshot_tick, snapshot_identity)
  local local_snake = local_account_id ~= nil and find_local_snake(state, local_account_id) or nil
  local clip_enabled, center_x_m, center_y_m =
    resolve_clip_center(state, local_account_id, local_snake)

  local snakes = state.snakes
  for i = 1, state.snake_capacity do
    local snake = snakes[i]
    if snake ~= nil
      and snake.in_use
      and (not clip_enabled or snake == local_snake
        or snake_within_radius(snake, center_x_m, center_y_m))
      and not encoder:reuse_row(i, snake.entity_id)
    then
      fill_snake_row(encoder, snake)
      encoder:add_snake(i)
    end
  end
  encoder:end_snakes()

  write_entities(state.pickups, false, write_pickup_entry, encoder, clip_enabled, center_x_m, center_y_m)
  encoder:end_pickups()

  write_entities(state.placed, true, write_placed_entry, encoder, clip_enabled, center_x_m, center_y_m)
  encoder:end_placed()

  write_entities(state.projectiles, true, write_projectile_entry, encoder, clip_enabled, center_x_m, center_y_m)
  encoder:end_projectiles()

  write_entities(state.effects, true, write_effect_entry, encoder, clip_enabled, center_x_m, center_y_m)
  encoder:end_effects()

  if local_account_id ~= nil then
    local session = state.sessions[local_account_id]
    if session ~= nil and session.entity_id ~= nil then
      fill_local_player_row(encoder, state, local_account_id, session)
      encoder:add_local_player()
    end
  end
  return encoder:finish()
end

return Snapshot
