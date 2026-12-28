-- 蛇头按固定步长持续推进，蛇身节按当前间距跟随。
local Kernel = require("common.arena_rules.api")
local State = require("server.arena.state")
local Collision = require("server.arena.collision")

local Config, Attributes, MovementStep = Kernel.Config, State.Attributes, Kernel.MovementStep
local sqrt, atan, max = math.sqrt, math.atan, math.max
local TICK_RATE = Config.TICK_RATE
local MAX_TURN_RAD_PER_TICK = MovementStep.MAX_TURN_RAD_PER_TICK
local HALF_WIDTH_M, HALF_HEIGHT_M = MovementStep.HALF_WIDTH_M, MovementStep.HALF_HEIGHT_M
local PATH_INITIAL_CAPACITY = 128

local Movement = {}

local function is_finite_number(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function ring_index(start, capacity, offset)
  return ((start - 1 + offset) % capacity) + 1
end

local function clear_direction_input(snake)
  snake.has_direction_input, snake.release_after_move = false, false
  snake.wall_turn_sign, snake.leaving_corner = 0, false
  snake.last_direction_input_tick, snake.target_heading_rad = nil, snake.heading_rad
end

local function ensure_path_capacity(snake, needed)
  local capacity = snake.path_capacity
  if capacity >= needed then return end
  local new_cap = max(capacity, PATH_INITIAL_CAPACITY)
  while new_cap < needed do new_cap = new_cap * 2 end
  local new_x, new_y = {}, {}
  for i = 1, new_cap do new_x[i], new_y[i] = 0, 0 end
  local old_x, old_y, count, start = snake.path_x_m, snake.path_y_m, snake.path_count, snake.path_start
  if old_x ~= nil and old_y ~= nil and count > 0 and capacity > 0 then
    for offset = 0, count - 1 do
      local old_index = ring_index(start, capacity, offset)
      new_x[offset + 1], new_y[offset + 1] = old_x[old_index], old_y[old_index]
    end
  end
  snake.path_x_m, snake.path_y_m, snake.path_capacity, snake.path_start = new_x, new_y, new_cap, 1
end

local function append_path_point(snake, x_m, y_m)
  local count, capacity = snake.path_count, snake.path_capacity
  if count <= 0 then
    ensure_path_capacity(snake, 1)
    snake.path_start, snake.path_count, snake.path_total_length_m = 1, 1, 0
    snake.path_x_m[1], snake.path_y_m[1] = x_m, y_m
    return
  end
  local newest = ring_index(snake.path_start, capacity, count - 1)
  local dx, dy = x_m - snake.path_x_m[newest], y_m - snake.path_y_m[newest]
  local seg_len = sqrt(dx * dx + dy * dy)
  if seg_len <= 0 then return end
  if count >= capacity then
    ensure_path_capacity(snake, count + 1)
    capacity = snake.path_capacity
  end
  local slot = ring_index(snake.path_start, capacity, count)
  snake.path_x_m[slot], snake.path_y_m[slot] = x_m, y_m
  snake.path_count = count + 1
  snake.path_total_length_m = snake.path_total_length_m + seg_len
end

local function trim_path(snake, spacing_m)
  local max_keep_m = (snake.segment_count + 1) * spacing_m
  local count, capacity, start = snake.path_count, snake.path_capacity, snake.path_start
  local px, py, total_len = snake.path_x_m, snake.path_y_m, snake.path_total_length_m
  while count >= 2 do
    local second = start < capacity and (start + 1) or 1
    local dx, dy = px[second] - px[start], py[second] - py[start]
    local first_len = sqrt(dx * dx + dy * dy)
    if total_len - first_len < max_keep_m then break end
    total_len = total_len - first_len
    start, count = second, count - 1
  end
  snake.path_start, snake.path_count, snake.path_total_length_m = start, count, total_len
end

local function constrain_head(snake, limit_x, limit_y)
  local sx, sy = snake.x_m, snake.y_m
  local x = sx < -limit_x and -limit_x or (sx > limit_x and limit_x or sx)
  local y = sy < -limit_y and -limit_y or (sy > limit_y and limit_y or sy)
  if x ~= sx or y ~= sy then
    snake.x_m, snake.y_m = x, y
    append_path_point(snake, x, y)
  end
end

local function sync_segments_body(snake, spacing_m, tick)
  local segment_count, seg_x, seg_y, count = snake.segment_count, snake.segment_x_m, snake.segment_y_m, snake.path_count
  if segment_count <= 0 or seg_x == nil or seg_y == nil or count <= 0 then return end
  spacing_m = spacing_m or Attributes.follow_spacing_m(snake, tick)
  local capacity, start, px, py = snake.path_capacity, snake.path_start, snake.path_x_m, snake.path_y_m
  local cur_slot = ((start - 1 + count - 1) % capacity) + 1
  local cur_x, cur_y = px[cur_slot], py[cur_slot]
  if count == 1 then
    for i = 1, segment_count do seg_x[i], seg_y[i] = cur_x, cur_y end
    return
  end
  local target_dist_m, travelled_m, seg_idx = spacing_m, 0.0, 1
  local next_slot = cur_slot
  for _ = 2, count do
    next_slot = next_slot > 1 and (next_slot - 1) or capacity
    local next_x, next_y = px[next_slot], py[next_slot]
    local dx, dy = next_x - cur_x, next_y - cur_y
    local seg_len = sqrt(dx * dx + dy * dy)
    if seg_len > 0 then
      while seg_idx <= segment_count and travelled_m + seg_len >= target_dist_m do
        local ratio = (target_dist_m - travelled_m) / seg_len
        seg_x[seg_idx], seg_y[seg_idx] = cur_x + dx * ratio, cur_y + dy * ratio
        seg_idx = seg_idx + 1
        target_dist_m = target_dist_m + spacing_m
      end
      travelled_m = travelled_m + seg_len
    end
    cur_x, cur_y = next_x, next_y
    if seg_idx > segment_count then return end
  end
  while seg_idx <= segment_count do
    seg_x[seg_idx], seg_y[seg_idx] = cur_x, cur_y
    seg_idx = seg_idx + 1
  end
end

function Movement.sync_segments(snake, spacing_m, tick)
  local radius_m = Collision.effective_radius_m(snake, tick)
  constrain_head(snake, HALF_WIDTH_M - radius_m, HALF_HEIGHT_M - radius_m)
  sync_segments_body(snake, spacing_m, tick)
end

function Movement.reset(state, snake)
  if snake == nil then return end
  snake.spawn_tick = state.tick
  clear_direction_input(snake)
  local spacing_m = Attributes.follow_spacing_m(snake, state.tick)
  local tail_dist_m = spacing_m * ((snake.segment_count or 0) + 1)
  ensure_path_capacity(snake, 2)
  snake.path_start, snake.path_count, snake.path_total_length_m = 1, 2, tail_dist_m
  snake.path_x_m[1] = snake.x_m - math.cos(snake.heading_rad) * tail_dist_m
  snake.path_y_m[1] = snake.y_m - math.sin(snake.heading_rad) * tail_dist_m
  snake.path_x_m[2], snake.path_y_m[2] = snake.x_m, snake.y_m
end

function Movement.set_direction_input(snake, direction_x, direction_y, tick)
  if snake == nil or not is_finite_number(direction_x) or not is_finite_number(direction_y) then return end
  if direction_x == 0 and direction_y == 0 then
    if tick ~= nil and snake.has_direction_input and snake.last_direction_input_tick == tick then
      snake.release_after_move = true
    else
      clear_direction_input(snake)
    end
    return
  end
  snake.has_direction_input, snake.release_after_move = true, false
  snake.last_direction_input_tick = tick
  snake.target_heading_rad = atan(direction_y, direction_x)
end

local function step_snake(snake, tick)
  local step_m = Attributes.speed_mps(snake, tick) / TICK_RATE
  local radius_m = Collision.effective_radius_m(snake, tick)
  local limit_x, limit_y = MovementStep.advance_head(
    snake, radius_m, step_m, MAX_TURN_RAD_PER_TICK, append_path_point
  )
  local spacing_m = Attributes.follow_spacing_m(snake, tick)
  append_path_point(snake, snake.x_m, snake.y_m)
  trim_path(snake, spacing_m)
  constrain_head(snake, limit_x, limit_y)
  sync_segments_body(snake, spacing_m, tick)
  if snake.release_after_move then clear_direction_input(snake) end
end

function Movement.step(state)
  local tick, snakes = state.tick, state.snakes
  for i = 1, state.snake_capacity do
    local snake = snakes[i]
    if snake ~= nil and snake.in_use and tick > snake.spawn_tick then step_snake(snake, tick) end
  end
end

return Movement
