-- 预分配均匀空间网格：每拍按位置重建链表索引，范围查询复用固定单元格头与候选缓冲。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

local Config, LIMITS = Kernel.Config, Protocol.LIMITS
local HALF_WIDTH_M, HALF_HEIGHT_M = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local CELL_SIZE_M = 10
local GRID_COLS = assert(math.tointeger(Config.ARENA.WIDTH_M / CELL_SIZE_M))
local GRID_ROWS = assert(math.tointeger(Config.ARENA.HEIGHT_M / CELL_SIZE_M))
local CELL_COUNT = GRID_COLS * GRID_ROWS
local MAX_SNAKES = assert(math.tointeger(LIMITS.MAX_SNAKES))
local MAX_SEGMENTS = assert(math.tointeger(LIMITS.MAX_SEGMENTS))
local MAX_PICKUPS = assert(math.tointeger(LIMITS.MAX_PICKUPS))
local MAX_PLACED = assert(math.tointeger(LIMITS.MAX_PLACED))
local CANDIDATE_TOKEN_LIMIT = 1000000000

local floor = math.floor

---@class SpatialGrid
---@field head_head integer[]
---@field head_next integer[]
---@field head_dirty integer[]
---@field head_dirty_count integer
---@field segment_head integer[]
---@field segment_dirty integer[]
---@field segment_dirty_count integer
---@field pickup_head integer[]
---@field pickup_next integer[]
---@field pickup_dirty integer[]
---@field pickup_dirty_count integer
---@field placed_head integer[]
---@field placed_next integer[]
---@field placed_dirty integer[]
---@field placed_dirty_count integer
---@field candidate_stamp integer[]
---@field candidate_slots integer[]
---@field head_death_flag boolean[]
---@field head_best_distance_sq number[]
---@field head_best_killer_id integer[]
---@field head_best_killer_slot integer[]
---@field perimeter_cells integer[]
---@field candidate_token integer
---@field candidate_count integer
local SpatialGrid = {
  CELL_SIZE_M = CELL_SIZE_M, GRID_COLS = GRID_COLS, GRID_ROWS = GRID_ROWS, SEGMENT_STRIDE = MAX_SEGMENTS,
}
SpatialGrid.__index = SpatialGrid

local function zero_array(size)
  local array = {}
  for i = 1, size do array[i] = 0 end
  return array
end

function SpatialGrid.cell_index(x_m, y_m)
  local col = floor((x_m + HALF_WIDTH_M) / CELL_SIZE_M) + 1
  if col < 1 then col = 1 elseif col > GRID_COLS then col = GRID_COLS end
  local row = floor((y_m + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
  if row < 1 then row = 1 elseif row > GRID_ROWS then row = GRID_ROWS end
  return (row - 1) * GRID_COLS + col
end

-- 蛇身网格条目编码的单一解码/推进接口：返回归属槽位、节索引与同格下一链表条目，全程标量零分配。
---@param snakes table[]
---@param entry integer
---@return integer slot, integer segment_index, integer next_entry
function SpatialGrid.decode_segment_entry(snakes, entry)
  ---@type integer
  local slot = (entry - 1) // MAX_SEGMENTS + 1
  ---@type integer
  local seg_idx = (entry - 1) % MAX_SEGMENTS + 1
  local owner = snakes[slot]
  local links = owner ~= nil and owner.segment_grid_next or nil
  ---@type integer
  local next_entry = (links ~= nil and links[seg_idx] or 0) or 0
  return slot, seg_idx, next_entry
end

function SpatialGrid.cell_range(x_m, y_m, radius_m)
  local min_col = floor((x_m - radius_m + HALF_WIDTH_M) / CELL_SIZE_M) + 1
  if min_col < 1 then min_col = 1 elseif min_col > GRID_COLS then min_col = GRID_COLS end
  local max_col = floor((x_m + radius_m + HALF_WIDTH_M) / CELL_SIZE_M) + 1
  if max_col < 1 then max_col = 1 elseif max_col > GRID_COLS then max_col = GRID_COLS end
  local min_row = floor((y_m - radius_m + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
  if min_row < 1 then min_row = 1 elseif min_row > GRID_ROWS then min_row = GRID_ROWS end
  local max_row = floor((y_m + radius_m + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
  if max_row < 1 then max_row = 1 elseif max_row > GRID_ROWS then max_row = GRID_ROWS end
  return min_col, max_col, min_row, max_row
end

---@return SpatialGrid
function SpatialGrid.new()
  return setmetatable({
    head_head = zero_array(CELL_COUNT), segment_head = zero_array(CELL_COUNT),
    pickup_head = zero_array(CELL_COUNT), placed_head = zero_array(CELL_COUNT),
    head_dirty = zero_array(CELL_COUNT), head_dirty_count = 0,
    segment_dirty = zero_array(CELL_COUNT), segment_dirty_count = 0,
    pickup_dirty = zero_array(CELL_COUNT), pickup_dirty_count = 0,
    placed_dirty = zero_array(CELL_COUNT), placed_dirty_count = 0,
    perimeter_cells = zero_array(CELL_COUNT),
    head_next = zero_array(MAX_SNAKES), candidate_stamp = zero_array(MAX_SNAKES),
    candidate_slots = zero_array(MAX_SNAKES), head_death_flag = zero_array(MAX_SNAKES),
    head_best_distance_sq = zero_array(MAX_SNAKES), head_best_killer_id = zero_array(MAX_SNAKES),
    head_best_killer_slot = zero_array(MAX_SNAKES),
    pickup_next = zero_array(MAX_PICKUPS), placed_next = zero_array(MAX_PLACED),
    candidate_token = 0, candidate_count = 0,
  }, SpatialGrid)
end

---@param state SimulationState
---@return SpatialGrid
function SpatialGrid.ensure(state)
  local grid = state.spatial_grid
  if grid == nil then
    grid = SpatialGrid.new()
    state.spatial_grid = grid
  end
  return grid
end

local function clear_dirty_heads(heads, dirty, dirty_count)
  for i = 1, dirty_count do
    heads[dirty[i]] = 0
  end
end

local function rebuild_point_list(head, next_links, dirty, dirty_count, list, count, require_in_use, active_limit)
  clear_dirty_heads(head, dirty, dirty_count)
  if list == nil or count <= 0 or (active_limit ~= nil and active_limit <= 0) then return 0 end
  local new_dirty_count = 0
  local remaining = active_limit
  for idx = 1, count do
    local item = list[idx]
    if item ~= nil and (not require_in_use or item.in_use) then
      local col = floor((item.x_m + HALF_WIDTH_M) / CELL_SIZE_M) + 1
      if col < 1 then col = 1 elseif col > GRID_COLS then col = GRID_COLS end
      local row = floor((item.y_m + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
      if row < 1 then row = 1 elseif row > GRID_ROWS then row = GRID_ROWS end
      local cell = (row - 1) * GRID_COLS + col
      local prev = head[cell]
      if prev == 0 then
        new_dirty_count = new_dirty_count + 1
        dirty[new_dirty_count] = cell
      end
      next_links[idx] = prev
      head[cell] = idx
      if remaining ~= nil then
        remaining = remaining - 1
        if remaining == 0 then break end
      end
    end
  end
  return new_dirty_count
end

-- 仅重建蛇头网格索引（供吸收、地雷、范围击杀等仅需蛇头的阶段复用）。
function SpatialGrid.rebuild_snake_heads(grid, state)
  local head_head, head_dirty = grid.head_head, grid.head_dirty
  clear_dirty_heads(head_head, head_dirty, grid.head_dirty_count)
  local head_dirty_count = 0
  local head_next, snakes = grid.head_next, state.snakes
  for slot = 1, state.snake_capacity do
    local snake = snakes[slot]
    if snake ~= nil and snake.in_use then
      local x_m, y_m = snake.x_m, snake.y_m
      if x_m ~= nil and y_m ~= nil then
        local col = floor((x_m + HALF_WIDTH_M) / CELL_SIZE_M) + 1
        if col < 1 then col = 1 elseif col > GRID_COLS then col = GRID_COLS end
        local row = floor((y_m + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
        if row < 1 then row = 1 elseif row > GRID_ROWS then row = GRID_ROWS end
        local cell = (row - 1) * GRID_COLS + col
        local prev = head_head[cell]
        if prev == 0 then
          head_dirty_count = head_dirty_count + 1
          head_dirty[head_dirty_count] = cell
        end
        head_next[slot] = prev
        head_head[cell] = slot
      end
    end
  end
  grid.head_dirty_count = head_dirty_count
end

function SpatialGrid.rebuild_snakes(grid, state)
  local head_head, segment_head = grid.head_head, grid.segment_head
  local head_dirty, seg_dirty = grid.head_dirty, grid.segment_dirty
  clear_dirty_heads(head_head, head_dirty, grid.head_dirty_count)
  clear_dirty_heads(segment_head, seg_dirty, grid.segment_dirty_count)
  local head_dirty_count, seg_dirty_count = 0, 0
  local head_next, snakes = grid.head_next, state.snakes
  for slot = 1, state.snake_capacity do
    local snake = snakes[slot]
    if snake ~= nil and snake.in_use then
      local x_m, y_m = snake.x_m, snake.y_m
      if x_m ~= nil and y_m ~= nil then
        local col = floor((x_m + HALF_WIDTH_M) / CELL_SIZE_M) + 1
        if col < 1 then col = 1 elseif col > GRID_COLS then col = GRID_COLS end
        local row = floor((y_m + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
        if row < 1 then row = 1 elseif row > GRID_ROWS then row = GRID_ROWS end
        local cell = (row - 1) * GRID_COLS + col
        local prev_head = head_head[cell]
        if prev_head == 0 then
          head_dirty_count = head_dirty_count + 1
          head_dirty[head_dirty_count] = cell
        end
        head_next[slot] = prev_head
        head_head[cell] = slot
        local segment_count = snake.segment_count or 0
        local seg_x, seg_y = snake.segment_x_m, snake.segment_y_m
        if segment_count > 0 and seg_x ~= nil and seg_y ~= nil then
          local seg_next = snake.segment_grid_next
          if seg_next == nil then
            seg_next = zero_array(MAX_SEGMENTS)
            snake.segment_grid_next = seg_next
          end
          local base_entry = (slot - 1) * MAX_SEGMENTS
          for idx = 1, segment_count do
            local sx, sy = seg_x[idx], seg_y[idx]
            if sx ~= nil and sy ~= nil then
              local scol = floor((sx + HALF_WIDTH_M) / CELL_SIZE_M) + 1
              if scol < 1 then scol = 1 elseif scol > GRID_COLS then scol = GRID_COLS end
              local srow = floor((sy + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
              if srow < 1 then srow = 1 elseif srow > GRID_ROWS then srow = GRID_ROWS end
              local seg_cell = (srow - 1) * GRID_COLS + scol
              local prev_seg = segment_head[seg_cell]
              if prev_seg == 0 then
                seg_dirty_count = seg_dirty_count + 1
                seg_dirty[seg_dirty_count] = seg_cell
              end
              seg_next[idx] = prev_seg
              segment_head[seg_cell] = base_entry + idx
            end
          end
        end
      end
    end
  end
  grid.head_dirty_count = head_dirty_count
  grid.segment_dirty_count = seg_dirty_count
end

function SpatialGrid.rebuild_pickups(grid, state)
  local pickups = state.pickups
  local active = pickups ~= nil and (pickups.capacity - pickups.free_top) or 0
  grid.pickup_dirty_count = rebuild_point_list(
    grid.pickup_head, grid.pickup_next, grid.pickup_dirty, grid.pickup_dirty_count,
    pickups and pickups.slots or nil, pickups and pickups.capacity or 0, true, active
  )
end

function SpatialGrid.rebuild_placed(grid, state)
  local placed = state.placed
  grid.placed_dirty_count = rebuild_point_list(
    grid.placed_head, grid.placed_next, grid.placed_dirty, grid.placed_dirty_count,
    placed, placed and #placed or 0, false, nil
  )
end

function SpatialGrid.begin_candidates(grid)
  local token = grid.candidate_token + 1
  if token >= CANDIDATE_TOKEN_LIMIT then
    local stamps = grid.candidate_stamp
    for i = 1, MAX_SNAKES do stamps[i] = 0 end
    token = 1
  end
  grid.candidate_token, grid.candidate_count = token, 0
  return token
end

function SpatialGrid.add_candidate(grid, slot, token)
  local stamps = grid.candidate_stamp
  if stamps[slot] == token then return false end
  stamps[slot] = token
  local count = grid.candidate_count + 1
  grid.candidate_count = count
  grid.candidate_slots[count] = slot
  return true
end

---@return integer[], integer
function SpatialGrid.sort_candidates(grid)
  local slots, count = grid.candidate_slots, grid.candidate_count
  for i = 2, count do
    local value, j = slots[i], i - 1
    while j >= 1 and slots[j] > value do
      slots[j + 1] = slots[j]
      j = j - 1
    end
    slots[j + 1] = value
  end
  return slots, count
end

return SpatialGrid
