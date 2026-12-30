-- 技能持有/施放/Buff 计时与拾取物吸附成长结算。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local SpatialGrid = require("server.arena.spatial_grid")
local State = require("server.arena.state")
local Pickups = require("server.arena.pickups")
local Collision = require("server.arena.collision")
local CombatSkills = require("server.arena.combat_skills")
local Movement = require("server.arena.movement")
local PlacedSkills = require("server.arena.placed_skills")

local Config, Formulas = Kernel.Config, Kernel.Formulas
local Events, Attributes, SKILLS = State.Events, State.Attributes, Protocol.SKILLS
local floor, cos, sin, sqrt = math.floor, math.cos, math.sin, math.sqrt
local FOOD_CFG, STAT_CFG, SKILL_CFG = Config.FOOD, Config.STAT_PICKUPS, Config.SKILLS
local HALF_WIDTH_M, HALF_HEIGHT_M = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local CELL_SIZE_M, GRID_COLS, GRID_ROWS = SpatialGrid.CELL_SIZE_M, SpatialGrid.GRID_COLS, SpatialGrid.GRID_ROWS
local MAX_SNAKES = assert(math.tointeger(Protocol.LIMITS.MAX_SNAKES))
local FORWARD_ARC_COS = cos(math.rad(Config.ABSORPTION.FORWARD_ARC_DEG / 2))
local MAX_HEAD_RADIUS_M = Config.ATTRIBUTES.SIZE.TEMP_MAX_DIAMETER_M / 2
local MAX_MAGNET_RADIUS_M = Config.ATTRIBUTES.MAGNET.TEMP_MAX_RADIUS_M
-- 半圆边界取闭区间，容忍 90° 三角函数在浮点运算下的微小误差。
local ARC_BOUNDARY_EPSILON_M = 1e-9

-- 预分配单拍标量缓存（热路径零分配）：避免每条蛇在同一拍内重复计算碰撞半径、吸附半径与朝向三角值。
---@type number[]
local cached_contact_r = {}
---@type number[]
local cached_contact_r_sq = {}
---@type number[]
local cached_magnet_r = {}
---@type number[]
local cached_magnet_r_sq = {}
---@type number[]
local cached_cos_h = {}
---@type number[]
local cached_sin_h = {}
for i = 1, MAX_SNAKES do
  cached_contact_r[i], cached_contact_r_sq[i] = 0, 0
  cached_magnet_r[i], cached_magnet_r_sq[i] = 0, 0
  cached_cos_h[i], cached_sin_h[i] = 1, 0
end

local BUFF_SPECS = {
  { skill = SKILLS.GOLDEN_BELL, ticks = "golden_bell_ticks", start = "golden_bell_start_tick", expires = "golden_bell_expires_tick" },
  { skill = SKILLS.SPEED_BOOTS, ticks = "speed_boots_ticks", start = "speed_boots_start_tick", expires = "speed_boots_expires_tick" },
  { skill = SKILLS.GIANTIZE, ticks = "giantize_ticks", start = "giantize_start_tick", expires = "giantize_expires_tick" },
  { skill = SKILLS.VACUUM, ticks = "vacuum_ticks", start = "vacuum_start_tick", expires = "vacuum_expires_tick" },
}
---@type table<string, { skill: string, ticks: string, start: string, expires: string }>
local BUFF_BY_SKILL = {}
for i = 1, #BUFF_SPECS do BUFF_BY_SKILL[BUFF_SPECS[i].skill] = BUFF_SPECS[i] end

local DIRECT_CASTERS = {
  [SKILLS.MUD_SWAMP] = PlacedSkills.cast_mud_swamp,
  [SKILLS.AUTO_TURRET] = PlacedSkills.cast_auto_turret,
  [SKILLS.DISGUISE_MINE] = PlacedSkills.cast_disguise_mine,
  [SKILLS.INK_BOMB] = CombatSkills.cast_ink_bomb,
  [SKILLS.FIRE_RING] = CombatSkills.cast_fire_ring,
  [SKILLS.SCALPEL] = CombatSkills.cast_scalpel,
}

local Skills = {}

function Skills.is_skill(skill)
  return type(skill) == "string" and Config.SKILLS[skill] ~= nil
end

function Skills.pickup(snake, skill)
  if snake == nil or not Skills.is_skill(skill) then return false end
  snake.held_skill = skill
  return true
end

function Skills.duration_ticks(skill)
  local cfg = Config.SKILLS[skill]
  if cfg == nil or cfg.DURATION_S == nil then return nil end
  local ticks = math.tointeger(cfg.DURATION_S * Config.TICK_RATE)
  return (ticks ~= nil and ticks >= 1) and ticks or nil
end

function Skills.can_cast(snake, skill)
  if snake == nil or snake.in_use == false or snake.leaving or snake.pending_death_cause ~= nil then
    return false
  end
  if snake.held_skill == nil or snake.held_skill ~= skill then return false end
  return BUFF_BY_SKILL[skill] ~= nil or DIRECT_CASTERS[skill] ~= nil
end

function Skills.cast(state, snake, skill, events, first_active_tick)
  if not Skills.can_cast(snake, skill) then return false end
  local active_from = first_active_tick or state.tick
  local caster = DIRECT_CASTERS[skill]
  if caster ~= nil then return caster(state, snake, events, active_from) end
  local ticks = Skills.duration_ticks(skill)
  if ticks == nil then return false end
  local spec = BUFF_BY_SKILL[skill]
  if spec == nil then return false end
  snake.held_skill = nil
  snake.skill_cast_seq = (snake.skill_cast_seq or 0) + 1
  snake[spec.ticks], snake[spec.start], snake[spec.expires] = ticks, active_from, active_from + ticks
  if events ~= nil then
    local e = Events.push(events, Protocol.EVENT_TYPES.SKILL_CAST, state.tick)
    if e ~= nil then
      e.entity_id, e.skill = snake.entity_id, skill
      e.x_m, e.y_m, e.heading_rad, e.duration_ticks = snake.x_m, snake.y_m, snake.heading_rad, ticks
    end
  end
  return true
end

function Skills.advance_buffs(state, tick)
  local snakes = state.snakes
  for i = 1, state.snake_capacity do
    local snake = snakes[i]
    if snake ~= nil and snake.in_use then
      local t = snake.golden_bell_ticks
      if t ~= nil and t > 0 and (tick == nil or tick > (snake.golden_bell_start_tick or 0)) then
        if t > 1 then snake.golden_bell_ticks = t - 1 else snake.golden_bell_ticks, snake.golden_bell_start_tick, snake.golden_bell_expires_tick = 0, 0, 0 end
      end
      t = snake.speed_boots_ticks
      if t ~= nil and t > 0 and (tick == nil or tick > (snake.speed_boots_start_tick or 0)) then
        if t > 1 then snake.speed_boots_ticks = t - 1 else snake.speed_boots_ticks, snake.speed_boots_start_tick, snake.speed_boots_expires_tick = 0, 0, 0 end
      end
      t = snake.giantize_ticks
      if t ~= nil and t > 0 and (tick == nil or tick > (snake.giantize_start_tick or 0)) then
        if t > 1 then snake.giantize_ticks = t - 1 else snake.giantize_ticks, snake.giantize_start_tick, snake.giantize_expires_tick = 0, 0, 0 end
      end
      t = snake.vacuum_ticks
      if t ~= nil and t > 0 and (tick == nil or tick > (snake.vacuum_start_tick or 0)) then
        if t > 1 then snake.vacuum_ticks = t - 1 else snake.vacuum_ticks, snake.vacuum_start_tick, snake.vacuum_expires_tick = 0, 0, 0 end
      end
    end
  end
end

-- 离房清理：按所有者实体与账号匹配移除放置物，保留其他实体。
function Skills.clear_placed_on_leave(state, owner_id, owner_account_id)
  return PlacedSkills.clear_by_owner(state, owner_id, owner_account_id)
end

-- 以下为阶段③吸附、拾取与 Food 积分成长结算（不对外导出内部几何辅助函数）。
local function can_absorb(snake, pickup)
  if snake == nil or pickup == nil or Pickups.is_in_cooldown(pickup, snake.entity_id) then return false end
  local kind = pickup.pickup_kind or pickup.kind
  if type(kind) ~= "string" then return false end
  if Config.FOOD[kind] ~= nil or Config.STAT_PICKUPS[kind] ~= nil then return true end
  return Skills.is_skill(kind) and snake.held_skill == nil
end

local function apply_pickup(snake, pickup_kind, tick)
  local stat_count = Attributes.apply_stat_pickup(snake, pickup_kind)
  if stat_count ~= nil then
    if Config.STAT_PICKUPS[pickup_kind].ATTRIBUTE == "SIZE" then Movement.sync_segments(snake, nil, tick) end
    return 0, stat_count
  end
  if Skills.pickup(snake, pickup_kind) then return 0, nil end
  local food = Config.FOOD[pickup_kind]
  if food == nil then return 0, nil end
  snake.score = Formulas.clampLiveScore(snake.score + food.SCORE)
  snake.segment_count = Formulas.segmentsFromScore(snake.score)
  snake.segment_x_m = snake.segment_x_m or {}
  snake.segment_y_m = snake.segment_y_m or {}
  Movement.sync_segments(snake, nil, tick)
  return food.SCORE, nil
end

local function pick_pickup(state, events, snake, pickup, pickup_index)
  local pickup_id, pickup_kind, x_m, y_m = pickup.entity_id, pickup.pickup_kind, pickup.x_m, pickup.y_m
  if not state.pickups:remove_at(pickup_index) then return false end
  local score_delta, stat_count = apply_pickup(snake, pickup_kind, state.tick)
  if events ~= nil then
    local e = Events.push(events, Protocol.EVENT_TYPES.PICKUP, state.tick)
    if e ~= nil then
      e.entity_id, e.pickup_id, e.pickup_kind = snake.entity_id, pickup_id, pickup_kind
      e.x_m, e.y_m, e.score_delta, e.stat_pickup_count = x_m, y_m, score_delta, stat_count
    end
  end
  return true
end

local function find_snake_by_id(state, entity_id)
  local snakes = state.snakes
  for i = 1, state.snake_capacity do
    local snake = snakes[i]
    if snake ~= nil and snake.in_use and snake.entity_id == entity_id then return snake, i end
  end
  return nil, 0
end

local function refresh_snake_magnet_cache(snakes, capacity, tick)
  local has_magnet = false
  for slot = 1, capacity do
    local snake = snakes[slot]
    if snake ~= nil and snake.in_use then
      local mr = Attributes.magnet_radius_m(snake, tick)
      cached_magnet_r[slot] = mr
      if mr > 0 then
        cached_magnet_r_sq[slot] = mr * mr
        cached_cos_h[slot] = cos(snake.heading_rad)
        cached_sin_h[slot] = sin(snake.heading_rad)
        has_magnet = true
      else
        cached_magnet_r_sq[slot] = 0
      end
    else
      cached_magnet_r[slot], cached_magnet_r_sq[slot] = 0, 0
    end
  end
  return has_magnet
end

local function find_absorbing_snake(state, pickup, grid, has_magnet)
  local owner_id = pickup.absorbed_by_entity_id or 0
  if owner_id ~= 0 then
    local owner, owner_slot = find_snake_by_id(state, owner_id)
    if owner ~= nil and can_absorb(owner, pickup) then return owner, owner_slot end
    pickup.absorbed_by_entity_id = 0
  end
  if not has_magnet then return nil, 0 end
  local kind = pickup.pickup_kind or pickup.kind
  if type(kind) ~= "string" then return nil, 0 end
  local is_food_or_stat = FOOD_CFG[kind] ~= nil or STAT_CFG[kind] ~= nil
  local is_skill_pickup = not is_food_or_stat and SKILL_CFG[kind] ~= nil
  if not is_food_or_stat and not is_skill_pickup then return nil, 0 end

  local snakes, head_head, head_next = state.snakes, grid.head_head, grid.head_next
  local px, py = pickup.x_m, pickup.y_m
  local cd_id = pickup.cooldown_ticks > 0 and pickup.cooldown_entity_id or 0
  local min_col = floor((px - MAX_MAGNET_RADIUS_M + HALF_WIDTH_M) / CELL_SIZE_M) + 1
  if min_col < 1 then min_col = 1 elseif min_col > GRID_COLS then min_col = GRID_COLS end
  local max_col = floor((px + MAX_MAGNET_RADIUS_M + HALF_WIDTH_M) / CELL_SIZE_M) + 1
  if max_col < 1 then max_col = 1 elseif max_col > GRID_COLS then max_col = GRID_COLS end
  local min_row = floor((py - MAX_MAGNET_RADIUS_M + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
  if min_row < 1 then min_row = 1 elseif min_row > GRID_ROWS then min_row = GRID_ROWS end
  local max_row = floor((py + MAX_MAGNET_RADIUS_M + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
  if max_row < 1 then max_row = 1 elseif max_row > GRID_ROWS then max_row = GRID_ROWS end

  local best_slot = 0
  ---@type table?
  local best_snake = nil
  for row = min_row, max_row do
    local row_offset = (row - 1) * GRID_COLS
    for col = min_col, max_col do
      local slot = head_head[row_offset + col]
      while slot ~= 0 do
        if (best_slot == 0 or slot < best_slot) and cached_magnet_r[slot] > 0 then
          local snake = snakes[slot]
          if snake ~= nil and snake.in_use
            and (cd_id == 0 or cd_id ~= snake.entity_id)
            and (is_food_or_stat or snake.held_skill == nil)
          then
            local dx, dy = px - snake.x_m, py - snake.y_m
            local d2 = dx * dx + dy * dy
            if d2 <= cached_magnet_r_sq[slot]
              and dx * cached_cos_h[slot] + dy * cached_sin_h[slot] + ARC_BOUNDARY_EPSILON_M
                >= sqrt(d2) * FORWARD_ARC_COS
            then
              best_slot, best_snake = slot, snake
            end
          end
        end
        slot = head_next[slot]
      end
    end
  end
  if best_snake ~= nil then pickup.absorbed_by_entity_id = best_snake.entity_id end
  return best_snake, best_slot
end

function Skills.step_absorption(state, events)
  local grid = SpatialGrid.ensure(state)
  SpatialGrid.rebuild_snake_heads(grid, state)
  local tick, pickups, snakes = state.tick, state.pickups, state.snakes
  local capacity = state.snake_capacity
  for slot = 1, capacity do
    local snake = snakes[slot]
    if snake ~= nil and snake.in_use then
      local r = Collision.effective_radius_m(snake, tick)
      cached_contact_r[slot], cached_contact_r_sq[slot] = r, r * r
    else
      cached_contact_r[slot], cached_contact_r_sq[slot] = 0, 0
    end
  end
  local head_head, head_next = grid.head_head, grid.head_next
  local pickup_slots, pickup_cap = pickups.slots, pickups.capacity
  local remaining = pickup_cap - pickups.free_top
  for i = 1, pickup_cap do
    if remaining <= 0 then break end
    local pickup = pickup_slots[i]
    if pickup ~= nil and pickup.in_use then
      remaining = remaining - 1
      local px, py = pickup.x_m, pickup.y_m
      local cd_id = pickup.cooldown_ticks > 0 and pickup.cooldown_entity_id or 0
      local min_col = floor((px - MAX_HEAD_RADIUS_M + HALF_WIDTH_M) / CELL_SIZE_M) + 1
      if min_col < 1 then min_col = 1 elseif min_col > GRID_COLS then min_col = GRID_COLS end
      local max_col = floor((px + MAX_HEAD_RADIUS_M + HALF_WIDTH_M) / CELL_SIZE_M) + 1
      if max_col < 1 then max_col = 1 elseif max_col > GRID_COLS then max_col = GRID_COLS end
      local min_row = floor((py - MAX_HEAD_RADIUS_M + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
      if min_row < 1 then min_row = 1 elseif min_row > GRID_ROWS then min_row = GRID_ROWS end
      local max_row = floor((py + MAX_HEAD_RADIUS_M + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
      if max_row < 1 then max_row = 1 elseif max_row > GRID_ROWS then max_row = GRID_ROWS end
      local best_slot = 0
      ---@type table?
      local best_snake = nil
      for row = min_row, max_row do
        local row_offset = (row - 1) * GRID_COLS
        for col = min_col, max_col do
          local slot = head_head[row_offset + col] or 0
          while slot ~= 0 do
            if best_slot == 0 or slot < best_slot then
              local snake = snakes[slot]
              if snake ~= nil and snake.in_use and (cd_id == 0 or cd_id ~= snake.entity_id) then
                local dx, dy = px - snake.x_m, py - snake.y_m
                if dx * dx + dy * dy <= (cached_contact_r_sq[slot] or 0) then
                  best_slot, best_snake = slot, snake
                end
              end
            end
            slot = head_next[slot] or 0
          end
        end
      end
      if best_snake ~= nil and pick_pickup(state, events, best_snake, pickup, i) then
        local r = Collision.effective_radius_m(best_snake, tick)
        cached_contact_r[best_slot], cached_contact_r_sq[best_slot] = r, r * r
      end
    end
  end
  -- 仅在直接接触拾取结算完成后初始化阶段局部提示，避免漏判刚经直接接触获得磁场的蛇。
  local has_magnet = refresh_snake_magnet_cache(snakes, capacity, tick)
  remaining = pickup_cap - pickups.free_top
  for i = 1, pickup_cap do
    if remaining <= 0 then break end
    local pickup = pickup_slots[i]
    if pickup ~= nil and pickup.in_use then
      remaining = remaining - 1
      if has_magnet or (pickup.absorbed_by_entity_id or 0) ~= 0 then
        local snake, snake_slot = find_absorbing_snake(state, pickup, grid, has_magnet)
        if snake ~= nil then
          local dx, dy = snake.x_m - pickup.x_m, snake.y_m - pickup.y_m
          local dist_m = sqrt(dx * dx + dy * dy)
          local step_m = Formulas.absorptionSpeedMps(Attributes.speed_mps(snake, tick)) / Config.TICK_RATE
          local contact_r = snake_slot > 0 and cached_contact_r[snake_slot] or Collision.effective_radius_m(snake, tick)
          if dist_m <= step_m + contact_r then
            pickup.x_m, pickup.y_m = snake.x_m, snake.y_m
            if pick_pickup(state, events, snake, pickup, i) then
              if snake_slot > 0 then
                local r = Collision.effective_radius_m(snake, tick)
                cached_contact_r[snake_slot], cached_contact_r_sq[snake_slot] = r, r * r
                local mr = Attributes.magnet_radius_m(snake, tick)
                cached_magnet_r[snake_slot] = mr
                if mr > 0 then
                  cached_magnet_r_sq[snake_slot] = mr * mr
                  cached_cos_h[snake_slot] = cos(snake.heading_rad)
                  cached_sin_h[snake_slot] = sin(snake.heading_rad)
                  has_magnet = true
                end
              elseif not has_magnet and Attributes.magnet_radius_m(snake, tick) > 0 then
                has_magnet = refresh_snake_magnet_cache(snakes, capacity, tick)
              end
            end
          else
            local ratio = step_m / dist_m
            pickup.x_m, pickup.y_m = pickup.x_m + dx * ratio, pickup.y_m + dy * ratio
          end
        end
      end
    end
  end
end

return Skills
