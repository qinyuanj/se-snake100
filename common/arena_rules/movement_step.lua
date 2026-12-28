-- 双端共享的确定性蛇头转向与沿墙滑行步进纯函数（零引擎依赖、零热路径分配）。
local Config = require("common.arena_rules.config").Config

local abs, atan, min, max, cos, sin = math.abs, math.atan, math.min, math.max, math.cos, math.sin
local TICK_RATE, TWO_PI = Config.TICK_RATE, math.pi * 2
local MAX_TURN_RAD_PER_TICK = math.rad(Config.MOVEMENT.TURN_RATE_DEG_PER_S) / TICK_RATE
local HALF_WIDTH_M, HALF_HEIGHT_M = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local CONTACT_EPSILON_M, DIRECTION_EPSILON = 1e-9, 1e-10
local WALL_RETURN_LOOKAHEAD_TICKS = 2

local MovementStep = {
  MAX_TURN_RAD_PER_TICK = MAX_TURN_RAD_PER_TICK,
  HALF_WIDTH_M = HALF_WIDTH_M,
  HALF_HEIGHT_M = HALF_HEIGHT_M,
}

function MovementStep.normalize_angle(rad)
  local normalized = rad % TWO_PI
  return normalized > math.pi and (normalized - TWO_PI) or normalized
end

function MovementStep.direction_components(angle)
  local dx = abs(angle) == math.pi / 2 and 0 or cos(angle)
  local dy = angle % math.pi == 0 and 0 or sin(angle)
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

function MovementStep.turn_towards(heading, target, max_turn_rad)
  local max_turn = max_turn_rad or MAX_TURN_RAD_PER_TICK
  local delta = MovementStep.normalize_angle(target - heading)
  if delta > max_turn then
    return MovementStep.normalize_angle(heading + max_turn)
  elseif delta < -max_turn then
    return MovementStep.normalize_angle(heading - max_turn)
  end
  return MovementStep.normalize_angle(target)
end

local function follow_wall_turn(actor, limit_x, limit_y, step_m, max_turn_rad, input_x, input_y)
  local sign = actor.wall_turn_sign
  local tangent = actor.wall_tangent_rad
  local tx, ty = MovementStep.direction_components(tangent)
  local nx, ny = -sign * ty, sign * tx
  if input_x * nx + input_y * ny < 0 or input_x * tx + input_y * ty < -DIRECTION_EPSILON then
    actor.wall_turn_sign = 0
    return MovementStep.turn_towards(actor.heading_rad, actor.target_heading_rad, max_turn_rad)
  end
  if MovementStep.normalize_angle(tangent - actor.heading_rad) * sign > DIRECTION_EPSILON then
    return MovementStep.turn_towards(actor.heading_rad, tangent, max_turn_rad)
  end
  -- 瞄准墙上前方两拍的位置，临近内缘时保留一拍转角，避免渐近而永不触边。
  local gap_m = nx ~= 0 and (limit_x - nx * actor.x_m) or (limit_y - ny * actor.y_m)
  local approach = max(max_turn_rad, atan(gap_m, step_m * WALL_RETURN_LOOKAHEAD_TICKS))
  return MovementStep.turn_towards(actor.heading_rad, tangent + sign * approach, max_turn_rad)
end

function MovementStep.steer(actor, limit_x, limit_y, step_m, max_turn_rad)
  local heading = actor.heading_rad
  if not actor.has_direction_input then return heading end
  local max_turn = max_turn_rad or MAX_TURN_RAD_PER_TICK
  local target = actor.target_heading_rad
  local vertical = abs(actor.x_m) == limit_x and abs(heading) == math.pi / 2
  local horizontal = abs(actor.y_m) == limit_y and heading % math.pi == 0
  if actor.wall_turn_sign ~= 0 then
    return follow_wall_turn(actor, limit_x, limit_y, step_m, max_turn, MovementStep.direction_components(target))
  end
  if vertical or horizontal then
    local dx, dy = MovementStep.direction_components(target)
    local outward = vertical and dx * actor.x_m or dy * actor.y_m
    if outward >= 0 then
      local tangent = vertical and dy or dx
      local forward = vertical and sin(heading) or cos(heading)
      local along = tangent * forward
      if along > DIRECTION_EPSILON then actor.leaving_corner = false end
      if actor.leaving_corner or outward == 0 or along >= -DIRECTION_EPSILON then return heading end
      -- 两条反向切线相差恰好半圈，首拍必须选经过场内的一侧。
      local cross = vertical and forward * actor.x_m or -forward * actor.y_m
      actor.wall_turn_sign = cross > 0 and 1 or -1
      actor.wall_tangent_rad = MovementStep.normalize_angle(heading + math.pi)
      return MovementStep.normalize_angle(heading + actor.wall_turn_sign * max_turn)
    end
  end
  actor.leaving_corner = false
  return MovementStep.turn_towards(heading, target, max_turn)
end

-- 单步推进蛇头坐标与朝向；on_point 非空时在触边钳制与拐角处回调，供调用方记录路径。
function MovementStep.advance_head(actor, radius_m, remaining_m, max_turn_rad, on_point)
  local limit_x, limit_y = HALF_WIDTH_M - radius_m, HALF_HEIGHT_M - radius_m
  local sx, sy = actor.x_m, actor.y_m
  local cx = sx < -limit_x and -limit_x or (sx > limit_x and limit_x or sx)
  local cy = sy < -limit_y and -limit_y or (sy > limit_y and limit_y or sy)
  if cx ~= sx or cy ~= sy then
    actor.x_m, actor.y_m = cx, cy
    if on_point ~= nil then on_point(actor, cx, cy) end
  end
  actor.heading_rad = MovementStep.steer(actor, limit_x, limit_y, remaining_m, max_turn_rad)
  local x, y = actor.x_m, actor.y_m
  local dx, dy = MovementStep.direction_components(actor.heading_rad)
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
    actor.leaving_corner, actor.wall_turn_sign = false, 0
    if actor.has_direction_input and abs(x) >= limit_x - CONTACT_EPSILON_M
      and abs(y) >= limit_y - CONTACT_EPSILON_M
    then
      local input_x, input_y = MovementStep.direction_components(actor.target_heading_rad)
      actor.leaving_corner = input_x * x >= 0 and input_y * y >= 0
    end
    remaining_m = max(0, remaining_m - travel_m)
    if on_point ~= nil then on_point(actor, x, y) end
    actor.heading_rad = atan(dy, dx)
  end
  actor.x_m, actor.y_m = x + dx * remaining_m, y + dy * remaining_m
  return limit_x, limit_y
end

return MovementStep
