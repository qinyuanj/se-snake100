-- 蛇头边界、蛇身与双蛇头碰撞判定及击杀归属。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local SpatialGrid = require("server.arena.spatial_grid")
local State = require("server.arena.state")
local Pickups = require("server.arena.pickups")

local Config = Kernel.Config
local Events, Attributes, Revive = State.Events, State.Attributes, State.Revive
local floor = math.floor
local HALF_WIDTH_M, HALF_HEIGHT_M = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local CELL_SIZE_M, GRID_COLS, GRID_ROWS = SpatialGrid.CELL_SIZE_M, SpatialGrid.GRID_COLS, SpatialGrid.GRID_ROWS
local SEGMENT_STRIDE = SpatialGrid.SEGMENT_STRIDE
local MAX_HEAD_RADIUS_M = Config.ATTRIBUTES.SIZE.TEMP_MAX_DIAMETER_M / 2
local SNAKE_HITBOX_SCALE = Config.SNAKE.COLLISION_HITBOX_SCALE
local MAX_SNAKES = assert(math.tointeger(Protocol.LIMITS.MAX_SNAKES))
local KILL_DISTANCE_TIE_EPSILON_SQ = 1e-12

-- 预分配单拍碰撞标量缓存（热路径零分配）：同一碰撞阶段内蛇的无敌态与半径不变。
---@type boolean[]
local cached_vulnerable = {}
---@type number[]
local cached_radius = {}
for i = 1, MAX_SNAKES do
  cached_vulnerable[i], cached_radius[i] = false, 0
end

local Collision = {}

function Collision.is_invulnerable(snake, tick)
  if snake == nil or snake.in_use == false then return false end
  local pt = snake.protection_ticks
  if pt == nil then
    local buffs = snake.buffs
    if buffs ~= nil then pt = buffs.protection_ticks end
  end
  if pt ~= nil and pt > 0 then
    local pe = snake.protection_expires_tick
    if tick == nil or pe == nil or pe <= 0 or tick < pe then return true end
  end
  local gt = snake.golden_bell_ticks
  if gt == nil then
    local buffs = snake.buffs
    if buffs ~= nil then gt = buffs.golden_bell_ticks end
  end
  if gt ~= nil and gt > 0 then
    local ge = snake.golden_bell_expires_tick
    if tick == nil or ge == nil or ge <= 0 or tick < ge then return true end
  end
  return false
end

function Collision.effective_radius_m(snake, tick)
  return snake ~= nil and Attributes.head_collision_radius_m(snake, tick) or 0
end

local function mark_death_fields(snake, cause, killer_id, killer_kind, killer_account_id, pre_death_score)
  if snake.pending_death_cause ~= nil then return end
  snake.pre_death_score, snake.pending_death_cause = pre_death_score, cause
  if killer_id == nil or killer_id <= 0 then
    snake.pending_killer_id, snake.pending_killer_kind, snake.pending_killer_account_id = 0, nil, nil
    return
  end
  snake.pending_killer_id, snake.pending_killer_kind, snake.pending_killer_account_id =
    killer_id, killer_kind, killer_account_id
end

function Collision.mark_death_by(snake, cause, killer_id, killer_kind, killer_account_id, pre_death_score)
  if snake ~= nil then
    mark_death_fields(snake, cause, killer_id, killer_kind, killer_account_id, pre_death_score)
  end
end

local function try_update_killer(best_id, best_slot, min_sq, slot, dist_sq, killer_id, killer_slot)
  if dist_sq <= min_sq[slot] + KILL_DISTANCE_TIE_EPSILON_SQ
    and (best_id[slot] == 0 or killer_id < best_id[slot])
  then
    best_id[slot], best_slot[slot] = killer_id, killer_slot
  end
end

local function scan_head_contacts(grid, snakes, capacity, choose_killers)
  local head_head, head_next = grid.head_head, grid.head_next
  local death_flag, min_sq = grid.head_death_flag, grid.head_best_distance_sq
  local best_id, best_slot = grid.head_best_killer_id, grid.head_best_killer_slot
  local head_contact_radius_m, pair_count = MAX_HEAD_RADIUS_M * 2, 0
  for i = 1, capacity do
    if cached_vulnerable[i] then
      local first = snakes[i]
      if first.pending_death_cause == nil then
        local first_r, fx, fy = cached_radius[i], first.x_m, first.y_m
        local token = SpatialGrid.begin_candidates(grid)
        local min_col = floor((fx - head_contact_radius_m + HALF_WIDTH_M) / CELL_SIZE_M) + 1
        if min_col < 1 then min_col = 1 elseif min_col > GRID_COLS then min_col = GRID_COLS end
        local max_col = floor((fx + head_contact_radius_m + HALF_WIDTH_M) / CELL_SIZE_M) + 1
        if max_col < 1 then max_col = 1 elseif max_col > GRID_COLS then max_col = GRID_COLS end
        local min_row = floor((fy - head_contact_radius_m + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
        if min_row < 1 then min_row = 1 elseif min_row > GRID_ROWS then min_row = GRID_ROWS end
        local max_row = floor((fy + head_contact_radius_m + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
        if max_row < 1 then max_row = 1 elseif max_row > GRID_ROWS then max_row = GRID_ROWS end
        for row = min_row, max_row do
          local row_offset = (row - 1) * GRID_COLS
          for col = min_col, max_col do
            local slot = head_head[row_offset + col]
            while slot ~= 0 do
              if slot > i and cached_vulnerable[slot] then SpatialGrid.add_candidate(grid, slot, token) end
              slot = head_next[slot]
            end
          end
        end
        if grid.candidate_count > 0 then
          local candidates, count = SpatialGrid.sort_candidates(grid)
          for idx = 1, count do
            local slot = candidates[idx] or 0
            local second = snakes[slot]
            if second ~= nil and second.pending_death_cause == nil then
              local radius_sum = ((first_r or 0) + (cached_radius[slot] or 0)) * SNAKE_HITBOX_SCALE
              local dx, dy = fx - second.x_m, fy - second.y_m
              local dist_sq = dx * dx + dy * dy
              if dist_sq <= radius_sum * radius_sum then
                if choose_killers then
                  try_update_killer(best_id, best_slot, min_sq, i, dist_sq, second.entity_id, slot)
                  try_update_killer(best_id, best_slot, min_sq, slot, dist_sq, first.entity_id, i)
                else
                  death_flag[i], death_flag[slot] = true, true
                  if dist_sq < min_sq[i] then min_sq[i] = dist_sq end
                  if dist_sq < min_sq[slot] then min_sq[slot] = dist_sq end
                  pair_count = pair_count + 1
                end
              end
            end
          end
        end
      end
    end
  end
  return pair_count
end

local function settle_head_on_head(grid, snakes, capacity)
  local death_flag, min_sq = grid.head_death_flag, grid.head_best_distance_sq
  local best_id, best_slot = grid.head_best_killer_id, grid.head_best_killer_slot
  for i = 1, capacity do
    death_flag[i], min_sq[i], best_id[i], best_slot[i] = false, math.huge, 0, 0
  end
  if scan_head_contacts(grid, snakes, capacity, false) == 0 then return end
  scan_head_contacts(grid, snakes, capacity, true)
  local cause = Protocol.DEATH_CAUSES.HEAD_ON_HEAD
  for i = 1, capacity do
    if death_flag[i] then
      local victim, killer = snakes[i], snakes[best_slot[i]]
      if victim ~= nil and killer ~= nil and victim.in_use and victim.pending_death_cause == nil then
        mark_death_fields(victim, cause, best_id[i], killer.kind, killer.account_id)
      end
    end
  end
end

function Collision.step(state)
  local tick, snakes, capacity = state.tick, state.snakes, state.snake_capacity
  local grid = SpatialGrid.ensure(state)
  SpatialGrid.rebuild_snakes(grid, state)
  for i = 1, capacity do
    local snake = snakes[i]
    if snake ~= nil and snake.in_use and not Collision.is_invulnerable(snake, tick) then
      cached_vulnerable[i] = true
      cached_radius[i] = Attributes.head_collision_radius_m(snake, tick)
    else
      cached_vulnerable[i], cached_radius[i] = false, 0
    end
  end
  local segment_head = grid.segment_head
  settle_head_on_head(grid, snakes, capacity)
  for i = 1, capacity do
    if cached_vulnerable[i] then
      local head = snakes[i]
      if head.pending_death_cause == nil then
        local head_r, hx, hy = cached_radius[i] or 0, head.x_m, head.y_m
        local query_r = head_r + MAX_HEAD_RADIUS_M
        local min_col = floor((hx - query_r + HALF_WIDTH_M) / CELL_SIZE_M) + 1
        if min_col < 1 then min_col = 1 elseif min_col > GRID_COLS then min_col = GRID_COLS end
        local max_col = floor((hx + query_r + HALF_WIDTH_M) / CELL_SIZE_M) + 1
        if max_col < 1 then max_col = 1 elseif max_col > GRID_COLS then max_col = GRID_COLS end
        local min_row = floor((hy - query_r + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
        if min_row < 1 then min_row = 1 elseif min_row > GRID_ROWS then min_row = GRID_ROWS end
        local max_row = floor((hy + query_r + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
        if max_row < 1 then max_row = 1 elseif max_row > GRID_ROWS then max_row = GRID_ROWS end
        local best_owner_slot = 0
        ---@type table?
        local best_owner = nil
        for row = min_row, max_row do
          local row_offset = (row - 1) * GRID_COLS
          for col = min_col, max_col do
            local entry = segment_head[row_offset + col] or 0
            while entry ~= 0 do
              local owner_slot = (entry - 1) // SEGMENT_STRIDE + 1
              local seg_idx = (entry - 1) % SEGMENT_STRIDE + 1
              local owner = snakes[owner_slot]
              local owner_next = owner ~= nil and owner.segment_grid_next or nil
              local next_entry = owner_next ~= nil and (owner_next[seg_idx] or 0) or 0
              if owner_slot ~= i
                and (best_owner_slot == 0 or owner_slot < best_owner_slot)
                and cached_vulnerable[owner_slot]
              then
                local seg_x, seg_y = owner.segment_x_m, owner.segment_y_m
                local sx, sy = seg_x and seg_x[seg_idx] or nil, seg_y and seg_y[seg_idx] or nil
                if sx ~= nil and sy ~= nil then
                  local threshold_m = (head_r + (cached_radius[owner_slot] or 0)) * SNAKE_HITBOX_SCALE
                  local dx, dy = sx - hx, sy - hy
                  if dx * dx + dy * dy <= threshold_m * threshold_m then
                    best_owner_slot, best_owner = owner_slot, owner
                  end
                end
              end
              entry = next_entry
            end
          end
        end
        if best_owner ~= nil then
          mark_death_fields(
            head, Protocol.DEATH_CAUSES.SNAKE_BODY, best_owner.entity_id, best_owner.kind, best_owner.account_id
          )
        end
      end
    end
  end
end

function Collision.settle_deaths(state, events)
  local tick, snakes = state.tick, state.snakes
  for i = 1, state.snake_capacity do
    local snake = snakes[i]
    if snake ~= nil and snake.in_use and snake.pending_death_cause ~= nil then
      local cause, killer_id, victim_id = snake.pending_death_cause, snake.pending_killer_id, snake.entity_id
      if events ~= nil then
        local death = Events.push(events, Protocol.EVENT_TYPES.DEATH, tick)
        if death ~= nil then
          death.entity_id, death.cause = victim_id, cause
          death.killer_id = killer_id > 0 and killer_id or nil
          death.x_m, death.y_m = snake.x_m, snake.y_m
        end
        if killer_id > 0 then
          local kill = Events.push(events, Protocol.EVENT_TYPES.KILL, tick)
          if kill ~= nil then kill.killer_id, kill.victim_id, kill.cause = killer_id, victim_id, cause end
          local killer_account = snake.pending_killer_account_id
          if snake.pending_killer_kind == Protocol.ENTITY_KINDS.PLAYER
            and type(killer_account) == "string" and #killer_account > 0
          then
            local delta = Events.push(events, Protocol.EVENT_TYPES.LEADERBOARD_DELTA, tick)
            if delta ~= nil then
              delta.board, delta.account_id, delta.delta = Protocol.LEADERBOARD_BOARDS.KILLS, killer_account, 1
            end
          end
        end
      end
      Pickups.settle_death(state, events, snake)
      Revive.begin_waiting(state, snake)
      state:release_snake_at(i)
    end
  end
end

return Collision
