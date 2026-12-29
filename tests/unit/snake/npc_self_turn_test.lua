-- server.arena 公开门面：NPC 自身蛇身接触右转防绕圈、忽略节数定标、冷却重装与边界优先级。
local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")
local H = require("tests.support.arena_test_helpers")

local Config = Kernel.Config
local MovementStep = Kernel.MovementStep
local TICK_RATE = Config.TICK_RATE
local FIXED_SEED, STEP_M = 20261220, H.BASE_STEP_M
local FOOD1_ROLL, FOOD5_ROLL, GOLDEN_BELL_ROLL = 1, 650, 901
local SELF_TURN_COOLDOWN_S = 0.5
local COOLDOWN_TICKS = assert(math.tointeger(SELF_TURN_COOLDOWN_S * TICK_RATE))
local MAX_TURN = math.rad(Config.MOVEMENT.TURN_RATE_DEG_PER_S) / TICK_RATE
local HITBOX_SELF_RADIUS_M = Config.SNAKE.BASE_DIAMETER_M * Config.SNAKE.COLLISION_HITBOX_SCALE
local GROW_TO_TICK, LURE_TICK = 139, 144
local LURE_LEFT_M = 1.6

local function snk(sim, id)
  return assert(H.find_snake_by_id(sim:snapshot(), id))
end

local function point_clearance(snap, x_m, y_m, skip_id)
  local min_d = math.huge
  for _, s in ipairs(snap.snakes) do
    if s.entity_id ~= skip_id then
      min_d = math.min(min_d, H.distance_between(s.x_m, s.y_m, x_m, y_m))
      for _, seg in ipairs(s.segments) do min_d = math.min(min_d, H.distance_between(seg.x_m, seg.y_m, x_m, y_m)) end
    end
  end
  return min_d
end

local function spawn_observer(sim, rng, tick)
  rng:push_float(H.unit_for_heading(0))
  rng:push_float(H.unit_for_spawn_x(-89))
  rng:push_float(H.unit_for_spawn_y(-89))
  assert.is_true(sim:submit("observer", H.enter_message(1, "observer:enter"), tick))
  assert.is_true(sim:submit("observer", H.select_color_message(2, "observer:color", 1), tick))
end

local function choose_isolated_npc(sim)
  local snap = sim:snapshot()
  local best, best_clear = nil, -1
  for _, s in ipairs(snap.snakes) do
    if s.kind == Protocol.ENTITY_KINDS.NPC and H.boundary_dist(s) >= 25 then
      local clearance = point_clearance(snap, s.x_m, s.y_m, s.entity_id)
      if clearance >= 25 and (clearance > best_clear or (clearance == best_clear and (best == nil or s.entity_id < best.entity_id))) then
        best, best_clear = s, clearance
      end
    end
  end
  return assert(best), best_clear
end

-- 离线确定性绕圈夹具：保护期前持续投喂 Food5 将孤立 NPC 养到 10 节以上，随后在最短转弯圆心侧放置固定诱饵。
local function run_circle_scenario(max_tick)
  local rng = FakeRng.scripted({ int_default = FOOD1_ROLL, float_default = 0.99 })
  local sim = Core.Simulation.new({ seed = FIXED_SEED, rng = rng })
  spawn_observer(sim, rng, 1)
  assert.are.equal(1, sim:step())
  sim:drain_events()
  H.step_to(sim, 5)
  local npc = choose_isolated_npc(sim)
  local id = npc.entity_id
  local frames, lure_x, lure_y = {}, nil, nil
  for tick = 6, max_tick do
    if tick <= GROW_TO_TICK and tick % 6 == 0 then
      local cur = snk(sim, id)
      local px = cur.x_m + math.cos(cur.heading_rad) * STEP_M
      local py = cur.y_m + math.sin(cur.heading_rad) * STEP_M
      rng:push_int(tick == 6 and GOLDEN_BELL_ROLL or FOOD5_ROLL)
      rng:push_float(H.unit_for_natural_x(px))
      rng:push_float(H.unit_for_natural_y(py))
    elseif tick == LURE_TICK then
      local cur = snk(sim, id)
      lure_x = cur.x_m - math.sin(cur.heading_rad) * LURE_LEFT_M
      lure_y = cur.y_m + math.cos(cur.heading_rad) * LURE_LEFT_M
      rng:push_int(FOOD1_ROLL)
      rng:push_float(H.unit_for_natural_x(lure_x))
      rng:push_float(H.unit_for_natural_y(lure_y))
    end
    assert.are.equal(tick, sim:step())
    if tick >= LURE_TICK then
      local snap = sim:snapshot()
      local actor = H.find_snake_by_id(snap, id)
      if actor ~= nil then
        local min_checked, checked_idx = math.huge, 0
        for idx = 4, #actor.segments do
          local d = H.distance_between(actor, actor.segments[idx])
          if d < min_checked then min_checked, checked_idx = d, idx end
        end
        local head_dist_lure = lure_x ~= nil and H.distance_between(actor.x_m, actor.y_m, lure_x, lure_y) or nil
        frames[tick] = {
          x_m = actor.x_m, y_m = actor.y_m, heading_rad = actor.heading_rad,
          segments = #actor.segments, min_checked = min_checked, checked_idx = checked_idx,
          contact = min_checked <= HITBOX_SELF_RADIUS_M,
          lure_dist = head_dist_lure,
        }
      end
    end
  end
  return id, frames, lure_x, lure_y
end

local function first_contact_tick(frames)
  for tick = LURE_TICK, GROW_TO_TICK + 100 do
    local f = frames[tick]
    if f ~= nil and f.contact then return tick end
  end
  return nil
end

local cached_circle, cached_lure = nil, nil
local function circle_scenario()
  if cached_circle == nil then
    local id, frames, lure_x, lure_y = run_circle_scenario(GROW_TO_TICK + 55)
    cached_circle = frames
    cached_lure = { entity_id = id, x_m = lure_x, y_m = lure_y }
  end
  return cached_circle, cached_lure
end

-- 离线确定性几何定标：用权威转向步进从直线进入最小转弯圆，按跟随间距插值检查第 k 节蛇身距离。
local function max_turn_path(step_m, ticks)
  local actor = {
    x_m = 0, y_m = 0, heading_rad = 0, target_heading_rad = 0,
    has_direction_input = true, release_after_move = false, last_direction_input_tick = 0,
    leaving_corner = false, wall_turn_sign = 0, wall_tangent_rad = 0,
  }
  local px, py = { -200, 0 }, { 0, 0 }
  local n = 2
  for _ = 1, ticks do
    actor.target_heading_rad = actor.heading_rad + math.pi / 2
    MovementStep.advance_head(actor, 0, step_m, MAX_TURN)
    n = n + 1
    px[n], py[n] = actor.x_m, actor.y_m
  end
  return px, py, n
end

local function first_contact_in_path(px, py, n, head_x, head_y, spacing_m, threshold_m, first_segment)
  local arc, cx, cy = 0, head_x, head_y
  local k, target_arc = first_segment, first_segment * spacing_m
  local threshold_sq = threshold_m * threshold_m
  for i = n, 2, -1 do
    local x0, y0 = px[i - 1], py[i - 1]
    local dx, dy = x0 - cx, y0 - cy
    local len = math.sqrt(dx * dx + dy * dy)
    if len > 0 then
      while target_arc <= arc + len do
        local r = (target_arc - arc) / len
        local sx, sy = cx + dx * r, cy + dy * r
        local ddx, ddy = sx - head_x, sy - head_y
        if ddx * ddx + ddy * ddy <= threshold_sq then return k end
        k = k + 1
        target_arc = k * spacing_m
      end
      arc = arc + len
    end
    cx, cy = x0, y0
  end
  return nil
end

local function earliest_self_contact_tick(first_segment, max_ticks)
  local speeds = { 5 }
  for percent = 100, 500, 10 do speeds[#speeds + 1] = Config.MOVEMENT.BASE_SPEED_MPS * percent / 100 end
  for _, speed_mps in ipairs(speeds) do
    local step_m = speed_mps / TICK_RATE
    local px, py, n = max_turn_path(step_m, max_ticks)
    for percent = 100, 500, 10 do
      local spacing_m = Config.SNAKE.BASE_DIAMETER_M * percent / 100
      local threshold_m = spacing_m * Config.SNAKE.COLLISION_HITBOX_SCALE
      for tick = 1, max_ticks do
        local hx, hy = px[n - max_ticks + tick], py[n - max_ticks + tick]
        if first_contact_in_path(px, py, n - max_ticks + tick + 1, hx, hy, spacing_m, threshold_m, first_segment) then
          return tick, speed_mps, spacing_m
        end
      end
    end
  end
  return nil
end

describe("server.arena 公开门面：NPC 自身蛇身接触右转防绕圈", function()
  it("确定性绕圈：蛇头接触第 4 节及以后自身蛇身时锁存目标朝向执行一次 90° 限速右转", function()
    local frames = circle_scenario()
    local contact_tick = assert(first_contact_tick(frames), "绕圈场景应在首圈产生自身蛇身接触")
    local f0 = assert(frames[contact_tick])
    assert.is_true(f0.segments >= 4 and f0.checked_idx >= 4)
    local locked = H.normalize_angle(f0.heading_rad - math.pi / 2)
    for step = 1, 8 do
      local before, after = assert(frames[contact_tick + step - 1]), assert(frames[contact_tick + step])
      local delta = H.normalize_angle(after.heading_rad - before.heading_rad)
      local expected = step < 8 and -MAX_TURN or -(math.pi / 2 - 7 * MAX_TURN)
      assert.is_near(expected, delta, 1e-9, "第 " .. step .. " 拍右转增量")
      assert.is_true(math.abs(delta) <= MAX_TURN + 1e-9)
      local turned = math.min(step * MAX_TURN, math.pi / 2)
      assert.is_near(H.normalize_angle(f0.heading_rad - turned), after.heading_rad, 1e-9)
    end
    local done = assert(frames[contact_tick + 8])
    assert.is_near(locked, done.heading_rad, 1e-9)
    local sustained = 0
    while frames[contact_tick + sustained + 1] ~= nil and frames[contact_tick + sustained + 1].contact do
      sustained = sustained + 1
    end
    assert.is_true(sustained >= 1, "右转期间蛇头仍在自身蛇身上持续接触，不应重复触发或原地打转")
  end)

  it("离线确定性定标：N=3 使 240° 以内最小转弯圆急转零误触，N=2 会在 240° 误触，基础蛇盘圈首圈咬尾可触发", function()
    local configured = Config.NPC.AI.SELF_TURN_IGNORED_SEGMENTS
    assert.are.equal(3, configured)
    local first_checked = configured + 1
    local hit_240, speed_mps, spacing_m = earliest_self_contact_tick(first_checked, 20)
    assert.is_nil(hit_240, string.format("N=3 应在 240° 急转内零误触，实际 v=%s s=%s", tostring(speed_mps), tostring(spacing_m)))
    local n2_hit = earliest_self_contact_tick(configured, 20)
    assert.are.equal(20, n2_hit, "N=2 应在 240° 急转末拍误触，证明 N=3 为最小忽略节数")
    local base_px, base_py, base_n = max_turn_path(Config.MOVEMENT.BASE_SPEED_MPS / TICK_RATE, 30)
    local base_threshold = Config.SNAKE.BASE_DIAMETER_M * Config.SNAKE.COLLISION_HITBOX_SCALE
    local loop_hit_k = nil
    for tick = 21, 30 do
      local path_n = base_n - 30 + tick
      local hx, hy = base_px[path_n], base_py[path_n]
      loop_hit_k = first_contact_in_path(
        base_px, base_py, path_n + 1, hx, hy, Config.SNAKE.BASE_DIAMETER_M, base_threshold, first_checked
      )
      if loop_hit_k ~= nil then break end
    end
    assert.are.equal(10, loop_hit_k, "基础体型 10 节蛇盘圈首圈应首次接触第 10 节")
  end)

  it("冷却与目标冻结：右转后保持锁存朝向直到满 15 tick 冷却，期间不追目标，冷却结束当拍重选并转向目标", function()
    local frames, lure = circle_scenario()
    local contact_tick = assert(first_contact_tick(frames))
    local locked = H.normalize_angle(frames[contact_tick].heading_rad - math.pi / 2)
    for tick = contact_tick + 8, contact_tick + COOLDOWN_TICKS do
      local f = assert(frames[tick])
      assert.is_near(locked, f.heading_rad, 1e-9, "右转完成后的冷却拍应保持锁存朝向直行: " .. tick)
    end
    local cooled = assert(frames[contact_tick + COOLDOWN_TICKS])
    local bearing = math.atan(lure.y_m - cooled.y_m, lure.x_m - cooled.x_m)
    local error_before = H.normalize_angle(bearing - cooled.heading_rad)
    assert.is_true(math.abs(error_before) > math.rad(60), "重选前目标方向应明显偏离锁存朝向")
    local steered = assert(frames[contact_tick + COOLDOWN_TICKS + 1])
    local delta = H.normalize_angle(steered.heading_rad - cooled.heading_rad)
    assert.is_near(error_before > 0 and MAX_TURN or -MAX_TURN, delta, 1e-9)
    assert.is_true(math.abs(H.normalize_angle(bearing - steered.heading_rad)) < math.abs(error_before))
  end)

  it("同种子绕圈右转场景轨迹与接触序列完全确定可复现", function()
    local frames_a, lure_a = circle_scenario()
    local _, frames_b, lure_bx, lure_by = run_circle_scenario(GROW_TO_TICK + 51)
    assert.are.equal(lure_a.x_m, lure_bx)
    assert.are.equal(lure_a.y_m, lure_by)
    for tick = LURE_TICK, GROW_TO_TICK + 51 do
      local a, b = assert(frames_a[tick]), assert(frames_b[tick])
      assert.are.equal(a.segments, b.segments)
      assert.are.equal(a.contact, b.contact)
      assert.is_near(a.x_m, b.x_m, 1e-9)
      assert.is_near(a.y_m, b.y_m, 1e-9)
      assert.is_near(a.heading_rad, b.heading_rad, 1e-9)
    end
  end)
end)
