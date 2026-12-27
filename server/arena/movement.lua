-- 蛇头按固定步长持续推进，蛇身节按当前间距跟随。
local Kernel = require("common.arena_rules.api")
local State = require("server.arena.state")
local Collision = require("server.arena.collision")

local Config, Attributes = Kernel.Config, State.Attributes
local sqrt, abs, atan, min, max = math.sqrt, math.abs, math.atan, math.min, math.max
local TICK_RATE, TWO_PI = Config.TICK_RATE, math.pi * 2
local MAX_TURN_RAD_PER_TICK = math.rad(Config.MOVEMENT.TURN_RATE_DEG_PER_S) / TICK_RATE
local HALF_WIDTH_M, HALF_HEIGHT_M = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local CONTACT_EPSILON_M, DIRECTION_EPSILON = 1e-9, 1e-10
local WALL_RETURN_LOOKAHEAD_TICKS = 2
local PATH_INITIAL_CAPACITY = 128

local Movement = {}

local function is_finite_number(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function normalize_angle(rad)
  local normalized = rad % TWO_PI
  return normalized > math.pi and (normalized - TWO_PI) or normalized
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

local function direction_components(angle)
  local dx = abs(angle) == math.pi / 2 and 0 or math.cos(angle)
  local dy = angle % math.pi == 0 and 0 or math.sin(angle)
  return dx, dy
end

local function distance_to_edge(position_m, direction, limit_m)
  if direction > 0 then
    return (limit_m - position_m) / direction, 1
  elseif direction < 0 then
    return (-limit_m - position_m) / direction, -1
  end
  return math.huge, 0
end

local function turn_towards(heading, target)
  local delta = normalize_angle(target - heading)
  if delta > MAX_TURN_RAD_PER_TICK then
    return normalize_angle(heading + MAX_TURN_RAD_PER_TICK)
  elseif delta < -MAX_TURN_RAD_PER_TICK then
    return normalize_angle(heading - MAX_TURN_RAD_PER_TICK)
  end
  return normalize_angle(target)
end

local function follow_wall_turn(snake, limit_x, limit_y, step_m, input_x, input_y)
  local sign = snake.wall_turn_sign
  local tangent = snake.wall_tangent_rad
  local tx, ty = direction_components(tangent)
  local nx, ny = -sign * ty, sign * tx
  if input_x * nx + input_y * ny < 0 or input_x * tx + input_y * ty < -DIRECTION_EPSILON then
    snake.wall_turn_sign = 0
    return turn_towards(snake.heading_rad, snake.target_heading_rad)
  end
  if normalize_angle(tangent - snake.heading_rad) * sign > DIRECTION_EPSILON then
    return turn_towards(snake.heading_rad, tangent)
  end
  -- 瞄准墙上前方两拍的位置，临近内缘时保留一拍转角，避免渐近而永不触边。
  local gap_m = nx ~= 0 and limit_x - nx * snake.x_m or limit_y - ny * snake.y_m
  local approach = max(MAX_TURN_RAD_PER_TICK, atan(gap_m, step_m * WALL_RETURN_LOOKAHEAD_TICKS))
  return turn_towards(snake.heading_rad, tangent + sign * approach)
end

local function steer(snake, limit_x, limit_y, step_m)
  local heading = snake.heading_rad
  if not snake.has_direction_input then return heading end
  local target = snake.target_heading_rad
  local vertical = abs(snake.x_m) == limit_x and abs(heading) == math.pi / 2
  local horizontal = abs(snake.y_m) == limit_y and heading % math.pi == 0
  if snake.wall_turn_sign ~= 0 then
    return follow_wall_turn(snake, limit_x, limit_y, step_m, direction_components(target))
  end
  if vertical or horizontal then
    local dx, dy = direction_components(target)
    local outward = vertical and dx * snake.x_m or dy * snake.y_m
    if outward >= 0 then
      local tangent = vertical and dy or dx
      local forward = vertical and math.sin(heading) or math.cos(heading)
      local along = tangent * forward
      if along > DIRECTION_EPSILON then snake.leaving_corner = false end
      if snake.leaving_corner or outward == 0 or along >= -DIRECTION_EPSILON then return heading end
      -- 两条反向切线相差恰好半圈，首拍必须选经过场内的一侧。
      local cross = vertical and forward * snake.x_m or -forward * snake.y_m
      snake.wall_turn_sign = cross > 0 and 1 or -1
      snake.wall_tangent_rad = normalize_angle(heading + math.pi)
      return normalize_angle(heading + snake.wall_turn_sign * MAX_TURN_RAD_PER_TICK)
    end
  end
  snake.leaving_corner = false
  return turn_towards(heading, target)
end

local function advance(snake, radius_m, remaining_m)
  local limit_x, limit_y = HALF_WIDTH_M - radius_m, HALF_HEIGHT_M - radius_m
  constrain_head(snake, limit_x, limit_y)
  snake.heading_rad = steer(snake, limit_x, limit_y, remaining_m)
  local x, y = snake.x_m, snake.y_m
  local dx, dy = direction_components(snake.heading_rad)
  while true do
    local to_x, side_x = distance_to_edge(x, dx, limit_x)
    local to_y, side_y = distance_to_edge(y, dy, limit_y)
    local travel_m = min(to_x, to_y)
    if travel_m > remaining_m + CONTACT_EPSILON_M then break end
    if abs(to_x - to_y) <= CONTACT_EPSILON_M then
      x, y = side_x * limit_x, side_y * limit_y
      dx, dy = 0, -side_y
    elseif to_x < to_y then
      x, y = side_x * limit_x, y + dy * to_x
      dx, dy = 0, abs(dy) > DIRECTION_EPSILON and side_y or -side_x
      if dy * y >= limit_y - CONTACT_EPSILON_M then dy = -dy end
    else
      x, y = x + dx * to_y, side_y * limit_y
      dx, dy = abs(dx) > DIRECTION_EPSILON and side_x or side_y, 0
      if dx * x >= limit_x - CONTACT_EPSILON_M then dx = -dx end
    end
    snake.leaving_corner, snake.wall_turn_sign = false, 0
    if snake.has_direction_input and abs(x) >= limit_x - CONTACT_EPSILON_M
      and abs(y) >= limit_y - CONTACT_EPSILON_M
    then
      local input_x, input_y = direction_components(snake.target_heading_rad)
      snake.leaving_corner = input_x * x >= 0 and input_y * y >= 0
    end
    remaining_m = max(0, remaining_m - travel_m)
    append_path_point(snake, x, y)
    snake.heading_rad = atan(dy, dx)
  end
  snake.x_m, snake.y_m = x + dx * remaining_m, y + dy * remaining_m
  return limit_x, limit_y
end

local function step_snake(snake, tick)
  local step_m = Attributes.speed_mps(snake, tick) / TICK_RATE
  local radius_m = Collision.effective_radius_m(snake, tick)
  local limit_x, limit_y = advance(snake, radius_m, step_m)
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
