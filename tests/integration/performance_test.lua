-- 满员性能、快照定标与热路径零新增分配契约。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Core = require("server.arena.api")
local ClientApp = require("client.gate.api")
local ArenaViewApi = require("client.arena_view.api")
local HH = require("tests.support.host_test_helpers")
local FullRoom = require("tests.support.full_room")
local NoAllocVisualFactory = require("tests.support.no_alloc_visual_factory")
local FakeRng = require("tests.support.fake_rng")
local SpatialGrid = require("server.arena.spatial_grid")
local ServerApp = require("server.gate.api")

local Config = Kernel.Config
local FIXED_STEP_S = 1 / Config.TICK_RATE
local SPAWN_PROTECTION_TICKS = Config.SPAWN.PROTECTION_S * Config.TICK_RATE
local NATURAL_SPAWN_INTERVAL_TICKS = assert(math.tointeger(
  Config.TICK_RATE / Config.NATURAL_SPAWN_POOL.RATE_PER_S
))
local KB = 1024
local FULL_PICKUP_COUNT = Config.NATURAL_SPAWN_POOL.MAX_COUNT + Config.DROP_POOL.SOFT_CAP
local CLIENT_WARMUP_FRAMES = 8
local CLIENT_MEASURED_FRAMES = 120

local function heap_kb()
  return collectgarbage("count")
end

local function select_color_message(seq, request_id, color_index)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, seq, {
    request_id = request_id,
    color_index = color_index,
  })
end

local function enter_room_message(seq, request_id)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, seq, {
    request_id = request_id,
  })
end

local function scripted_rng(values)
  local state_word = 777
  local index = 0
  local rng = {}
  function rng:next_float()
    state_word = (state_word * 48271) % 2147483647
    return (state_word - 1) / 2147483646
  end
  function rng:range_float(min_value, max_value)
    index = index + 1
    local value = values[index]
    if value ~= nil then
      return value
    end
    return min_value + (max_value - min_value) * self:next_float()
  end
  function rng:range_int(min_value, max_value)
    index = index + 1
    local value = values[index]
    if value ~= nil then
      return value
    end
    local span = max_value - min_value + 1
    return min_value + math.floor(self:next_float() * span) % span
  end
  return rng
end

local function find_snake_by_account(snapshot, account_id)
  for i = 1, #snapshot.snakes do
    if snapshot.snakes[i].account_id == account_id then
      return snapshot.snakes[i]
    end
  end
  return nil
end

local function count_protected_snakes(snapshot)
  local count = 0
  for i = 1, #snapshot.snakes do
    local protection = snapshot.snakes[i].buffs and snapshot.snakes[i].buffs.protection_ticks or 0
    if protection > 0 then
      count = count + 1
    end
  end
  return count
end

local function assert_full_room_load(snapshot, context)
  assert.are.equal(100, #snapshot.snakes, context .. " 存活蛇数必须为 100")
  assert.are.equal(0, count_protected_snakes(snapshot), context .. " 不应残留出生保护")
  assert.are.equal(FULL_PICKUP_COUNT, #snapshot.pickups, context .. " 拾取物数必须为 " .. tostring(FULL_PICKUP_COUNT))
  assert.are.equal(60, #snapshot.placed, context .. " 放置物数必须为 60")
end

-- 真人攻击者绕中心切向巡航，真人受害者以更高永久速度追尾蛇身中后段，形成确定性 snake_body 致死拍。
local function new_player_kill_sim()
  local margin_m = Config.SPAWN.BOUNDARY_MARGIN_M
  local min_x_m = -Config.ARENA.WIDTH_M / 2 + margin_m
  local max_x_m = Config.ARENA.WIDTH_M / 2 - margin_m
  local min_y_m = -Config.ARENA.HEIGHT_M / 2 + margin_m
  local max_y_m = Config.ARENA.HEIGHT_M / 2 - margin_m
  local function ux(x_m) return (x_m - min_x_m) / (max_x_m - min_x_m) end
  local function uy(y_m) return (y_m - min_y_m) / (max_y_m - min_y_m) end
  local function uh(h) return (h + math.pi) / (math.pi * 2) end
  local rng = FakeRng.new({
    unit_values = {
      uh(math.pi / 2), ux(25), uy(0),
      uh(math.pi / 2), ux(25), uy(-12),
    },
    unit_default = 0.37,
    int_default = 1,
    record_calls = false,
  })
  local sim = Core.Simulation.new({ seed = 20261221, rng = rng, npc_enabled = false })
  assert(sim:set_account_context("atk-player", { permanent_levels = { SNAKE_BODY = 10 } }))
  assert(sim:set_account_context("vic-player", { permanent_levels = { SNAKE_BODY = 6, SPEED = 4 } }))
  for index, account_id in ipairs({ "atk-player", "vic-player" }) do
    assert(sim:submit(account_id, enter_room_message(1, account_id .. "-enter"), 1))
    assert(sim:submit(account_id, select_color_message(2, account_id .. "-color", index), 1))
  end
  assert(sim:step() == 1)
  sim:drain_events()
  local snapshot = sim:snapshot()
  local attacker = assert(find_snake_by_account(snapshot, "atk-player"))
  local victim = assert(find_snake_by_account(snapshot, "vic-player"))
  assert.are.equal(Protocol.ENTITY_KINDS.PLAYER, attacker.kind)
  assert.are.equal(Protocol.ENTITY_KINDS.PLAYER, victim.kind)
  return sim, attacker.entity_id, victim.entity_id
end

local function steer_kill_pair(sim, tick, policy_state)
  if tick <= SPAWN_PROTECTION_TICKS + 1 then
    return
  end
  policy_state.seq = policy_state.seq + 1
  local snapshot = sim:snapshot()
  local attacker = assert(find_snake_by_account(snapshot, "atk-player"))
  local victim = assert(find_snake_by_account(snapshot, "vic-player"))
  local radius_m = math.sqrt(attacker.x_m * attacker.x_m + attacker.y_m * attacker.y_m)
  sim:submit("atk-player", Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, policy_state.seq * 2, {
    direction_x = -attacker.y_m / radius_m,
    direction_y = attacker.x_m / radius_m,
  }), tick)
  local segments = attacker.segments
  local target = segments[math.max(2, math.min(#segments, math.floor(#segments * 0.6)))]
    or { x_m = attacker.x_m, y_m = attacker.y_m }
  local dx, dy = target.x_m - victim.x_m, target.y_m - victim.y_m
  local length_m = math.sqrt(dx * dx + dy * dy)
  if length_m > 1e-6 then
    sim:submit("vic-player", Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, policy_state.seq * 2 + 1, {
      direction_x = dx / length_m,
      direction_y = dy / length_m,
    }), tick)
  end
end

local function find_player_kill_tick(sim, victim_id)
  local policy_state = { seq = 0 }
  for tick = 2, 400 do
    steer_kill_pair(sim, tick, policy_state)
    assert(sim:step() == tick)
    for _, event in ipairs(sim:drain_events()) do
      if event.event_type == Protocol.EVENT_TYPES.DEATH and event.entity_id == victim_id then
        return tick
      end
    end
  end
  error("未在 400 拍内观测到真人头撞身致死")
end

local function prepare_kill_boundary_tick(sim, kill_tick)
  local policy_state = { seq = 0 }
  for tick = 2, kill_tick - 1 do
    steer_kill_pair(sim, tick, policy_state)
    assert(sim:step() == tick)
    sim:drain_events()
  end
  steer_kill_pair(sim, kill_tick, policy_state)
  assert.are.same({}, sim:drain_events(), "致死计量拍之前不得残留未排空事件")
end

describe("满员性能与热路径契约", function()
  it("30 Hz 主循环在 100 蛇 + 500 拾取物 + 60 放置物下稳态零新增堆分配", function()
    local room = FullRoom.new()
    -- 预热越过 90 tick 出生保护期，确保计量窗内 100 蛇处于无保护实战稳态且每拍事件队列清空。
    for _ = 1, SPAWN_PROTECTION_TICKS + 5 do
      room:step()
      room:drain_events()
    end
    -- 业务前置条件只经计量窗外的公开快照观察，snapshot 分配不进入计量窗。
    assert_full_room_load(room.sim:snapshot(), "计量前")
    assert.are.same({}, room:drain_events())

    collectgarbage("collect")
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = heap_kb()
    local steps = 60
    for _ = 1, steps do
      room:step()
    end
    local delta_kb = heap_kb() - before_kb
    collectgarbage("restart")
    assert_full_room_load(room.sim:snapshot(), "计量后")
    assert.are.same({}, room:drain_events(), "稳态窗口结束后真实排空应无残留事件")
    assert.are.same({}, room:drain_events(), "重复排空必须返回空队列")
    assert.is_true(
      delta_kb <= 0.5,
      "主循环稳态堆增长应接近 0 KB，实际 " .. tostring(delta_kb) .. " KB"
    )
  end)

  it("满载炮台命中与爆出掉落热分支在单拍步进下零新增堆分配并产出完整事件", function()
    local room = FullRoom.new({ segment_scores = { 80 } })
    for _ = 1, SPAWN_PROTECTION_TICKS + 5 do
      room:step()
      room:drain_events()
    end
    local pre_snapshot = room.sim:snapshot()
    assert.are.equal(100, #pre_snapshot.snakes)
    assert.are.equal(0, count_protected_snakes(pre_snapshot))

    -- 预热一拍炮台命中与掉落，排除首次事件/掉落槽扩容干扰。
    room:stage_turret_hits(10)
    room:step()
    assert.is_true(#room:drain_events() >= 20)
    assert.are.same({}, room:drain_events())

    local total_delta_kb = 0
    for _ = 1, 6 do
      local staged = room:stage_turret_hits(10)
      assert.are.same({}, room:drain_events())
      collectgarbage("collect")
      collectgarbage("collect")
      collectgarbage("stop")
      local before_kb = heap_kb()
      room:step()
      total_delta_kb = total_delta_kb + (heap_kb() - before_kb)
      collectgarbage("restart")

      local drained = room:drain_events()
      local hit_by_turret = {}
      local drop_by_victim = {}
      local hit_count = 0
      local drop_count = 0
      for i = 1, #drained do
        local event = drained[i]
        if event.event_type == Protocol.EVENT_TYPES.SKILL_HIT then
          hit_count = hit_count + 1
          hit_by_turret[event.entity_id] = event
        elseif event.event_type == Protocol.EVENT_TYPES.DROP then
          drop_count = drop_count + 1
          drop_by_victim[event.source_entity_id] = event
        end
      end
      assert.are.equal(10, hit_count, "每拍应产出 10 条炮台命中事件")
      assert.are.equal(10, drop_count, "每拍应产出 10 条受击爆出掉落事件")
      for i = 1, #staged do
        local pair = staged[i]
        local hit = assert(hit_by_turret[pair.turret_id], "缺少预期炮台命中事件")
        assert.are.equal(pair.victim_id, hit.victim_id)
        assert.are.equal(Protocol.SKILLS.AUTO_TURRET, hit.skill)
        assert.are.equal(-10, hit.score_delta)
        local drop = assert(drop_by_victim[pair.victim_id], "缺少预期受击爆出掉落事件")
        assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drop.pickup_kind)
        assert.is_true(drop.pickup_id > 0)
        assert.are.equal(pair.victim_id, drop.source_entity_id)
      end
      assert.are.same({}, room:drain_events(), "真实排空后事件队列必须清空")
    end
    assert.are.equal(100, #room.sim:snapshot().snakes)
    assert.is_true(
      total_delta_kb <= 0.5,
      "满载炮台命中与掉落热分支累计堆增长应接近 0 KB，实际 " .. tostring(total_delta_kb) .. " KB"
    )
  end)

  it("满载贴脸拾取热分支在单拍步进下零新增堆分配并产出完整事件", function()
    local room = FullRoom.new()
    for _ = 1, SPAWN_PROTECTION_TICKS + 5 do
      room:step()
      room:drain_events()
    end
    assert.are.equal(100, #room.sim:snapshot().snakes)

    room:stage_head_pickups(10, Protocol.PICKUP_KINDS.FOOD10)
    room:step()
    assert.are.equal(10, #room:drain_events())
    assert.are.same({}, room:drain_events())

    local total_delta_kb = 0
    for _ = 1, 6 do
      local staged = room:stage_head_pickups(10, Protocol.PICKUP_KINDS.FOOD10)
      assert.are.same({}, room:drain_events())
      collectgarbage("collect")
      collectgarbage("collect")
      collectgarbage("stop")
      local before_kb = heap_kb()
      room:step()
      total_delta_kb = total_delta_kb + (heap_kb() - before_kb)
      collectgarbage("restart")

      local drained = room:drain_events()
      local pickup_by_snake = {}
      local pickup_count = 0
      for i = 1, #drained do
        local event = drained[i]
        if event.event_type == Protocol.EVENT_TYPES.PICKUP then
          pickup_count = pickup_count + 1
          pickup_by_snake[event.entity_id] = event
        end
      end
      assert.are.equal(10, pickup_count, "每拍应产出 10 条贴脸拾取事件")
      for i = 1, #staged do
        local pair = staged[i]
        local event = assert(pickup_by_snake[pair.snake_id], "缺少预期拾取事件")
        assert.are.equal(pair.pickup_id, event.pickup_id)
        assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, event.pickup_kind)
        assert.are.equal(10, event.score_delta)
      end
      assert.are.same({}, room:drain_events(), "真实排空后事件队列必须清空")
    end
    assert.are.equal(100, #room.sim:snapshot().snakes)
    assert.is_true(
      total_delta_kb <= 0.5,
      "满载贴脸拾取热分支累计堆增长应接近 0 KB，实际 " .. tostring(total_delta_kb) .. " KB"
    )
  end)

  it("触边并过角的单拍全速转向零新增堆分配且不产生死亡掉落", function()
    local sim = Core.Simulation.new({
      npc_enabled = false,
      rng = scripted_rng({ 0, 69.4, -89.9 }),
    })
    assert(sim:submit("wall-runner", enter_room_message(1, "wall-enter"), 1))
    assert(sim:submit("wall-runner", select_color_message(2, "wall-color", 1), 1))
    for _ = 1, 91 do
      sim:step()
    end
    local before = assert(find_snake_by_account(sim:snapshot(), "wall-runner"))
    assert.are.equal(0, before.buffs.protection_ticks)
    sim:drain_events()

    for tick = 92, 121 do
      collectgarbage("collect")
      collectgarbage("stop")
      local before_kb = heap_kb()
      sim:step()
      local delta_kb = heap_kb() - before_kb
      collectgarbage("restart")
      assert.is_true(delta_kb <= 0.5, "触边第 " .. tick .. " 拍堆增长 " .. delta_kb .. " KB")
    end

    local after = assert(find_snake_by_account(sim:snapshot(), "wall-runner"))
    assert.are.equal(before.entity_id, after.entity_id)
    assert.is_near(99.2, after.x_m, 1e-9)
    assert.is_near(-99.5, after.y_m, 1e-9)
    assert.is_near(math.pi, after.heading_rad, 1e-9)
    assert.are.same({}, sim:drain_events())
  end)

  it("真人有主头撞身致死、归属、击杀与榜单热分支在边界拍零新增堆分配", function()
    local discovery_sim = new_player_kill_sim()
    local discovery_victim = find_snake_by_account(discovery_sim:snapshot(), "vic-player")
    local kill_tick = find_player_kill_tick(discovery_sim, discovery_victim.entity_id)
    assert.is_true(kill_tick > SPAWN_PROTECTION_TICKS + 1, "致死拍必须位于出生保护期之外")

    -- 先完整预热多条相同致死轨迹，排除首次字符串驻留/事件槽冷启动；所有快照与布场均在计量窗外。
    for _ = 1, 3 do
      local warmup_sim = new_player_kill_sim()
      prepare_kill_boundary_tick(warmup_sim, kill_tick)
      warmup_sim:step()
      warmup_sim:drain_events()
    end

    local total_delta_kb = 0
    for _ = 1, 4 do
      local sim, attacker_id, victim_id = new_player_kill_sim()
      assert(attacker_id > 0)
      prepare_kill_boundary_tick(sim, kill_tick)
      local before_snapshot = sim:snapshot()
      assert.is_not_nil(find_snake_by_account(before_snapshot, "atk-player"))
      assert.is_not_nil(find_snake_by_account(before_snapshot, "vic-player"))

      collectgarbage("collect")
      collectgarbage("collect")
      collectgarbage("stop")
      local before_kb = heap_kb()
      assert(sim:step() == kill_tick)
      local delta_kb = heap_kb() - before_kb
      collectgarbage("restart")
      total_delta_kb = total_delta_kb + delta_kb

      local drained = sim:drain_events()
      assert.are.equal(4, #drained, "真人致死边界拍应恰好产出 DEATH/DROP/KILL/LEADERBOARD_DELTA 各一条")
      local by_type = {}
      for i = 1, #drained do
        by_type[drained[i].event_type] = drained[i]
      end
      local death = assert(by_type[Protocol.EVENT_TYPES.DEATH])
      local drop = assert(by_type[Protocol.EVENT_TYPES.DROP])
      local kill = assert(by_type[Protocol.EVENT_TYPES.KILL])
      local leaderboard = assert(by_type[Protocol.EVENT_TYPES.LEADERBOARD_DELTA])
      assert.are.equal(victim_id, death.entity_id)
      assert.are.equal(attacker_id, death.killer_id)
      assert.are.equal(Protocol.DEATH_CAUSES.SNAKE_BODY, death.cause)
      assert.are.equal(attacker_id, kill.killer_id)
      assert.are.equal(victim_id, kill.victim_id)
      assert.are.equal(Protocol.DEATH_CAUSES.SNAKE_BODY, kill.cause)
      assert.are.equal(Protocol.LEADERBOARD_BOARDS.KILLS, leaderboard.board)
      assert.are.equal("atk-player", leaderboard.account_id)
      assert.are.equal(1, leaderboard.delta)
      assert.are.equal(victim_id, drop.source_entity_id)
      assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drop.pickup_kind)
      assert.is_true(drop.pickup_id > 0)
      assert.is_not_nil(find_snake_by_account(sim:snapshot(), "atk-player"), "击杀归属者应保持存活")
      assert.are.same({}, sim:drain_events(), "真实排空后事件队列必须清空")
    end
    assert.is_true(
      total_delta_kb <= 0.5,
      "真人有主致死/击杀/榜单热分支累计堆增长应接近 0 KB，实际 " .. tostring(total_delta_kb) .. " KB"
    )
  end)

  it("三头同拍互撞结算边界拍复用预分配缓冲，零新增堆分配并产出完整事件", function()
    local Helpers = require("tests.support.arena_test_helpers")
    local collision_tick = 95
    local spawns = {
      Helpers.spawn_for_position_at("acc-a", 0, 0, 0, collision_tick),
      Helpers.spawn_for_position_at("acc-b", 0.3, 0.8, -math.pi / 2, collision_tick),
      Helpers.spawn_for_position_at("acc-c", -0.1, -0.8, math.pi / 2, collision_tick),
    }
    local function new_cluster_sim()
      local sim = Core.Simulation.new({
        rng = FakeRng.new({
          unit_values = {
            Helpers.unit_for_heading(spawns[1].heading_rad),
            Helpers.unit_for_spawn_x(spawns[1].x_m),
            Helpers.unit_for_spawn_y(spawns[1].y_m),
            Helpers.unit_for_heading(spawns[2].heading_rad),
            Helpers.unit_for_spawn_x(spawns[2].x_m),
            Helpers.unit_for_spawn_y(spawns[2].y_m),
            Helpers.unit_for_heading(spawns[3].heading_rad),
            Helpers.unit_for_spawn_x(spawns[3].x_m),
            Helpers.unit_for_spawn_y(spawns[3].y_m),
          },
          unit_default = 0.0,
          int_default = 1,
        }),
        npc_enabled = false,
      })
      for index, account_id in ipairs({ "acc-a", "acc-b", "acc-c" }) do
        assert(sim:submit(account_id, enter_room_message(1, account_id .. "-enter"), 1))
        assert(sim:submit(account_id, select_color_message(2, account_id .. "-color", index), 1))
      end
      assert(sim:step() == 1)
      sim:drain_events()
      for tick = 2, collision_tick - 1 do
        assert(sim:step() == tick)
        sim:drain_events()
      end
      assert.are.equal(3, #sim:snapshot().snakes)
      return sim
    end

    for _ = 1, 3 do
      local warmup_sim = new_cluster_sim()
      assert(warmup_sim:step() == collision_tick)
      warmup_sim:drain_events()
    end

    local total_delta_kb = 0
    for _ = 1, 4 do
      local sim = new_cluster_sim()
      collectgarbage("collect")
      collectgarbage("collect")
      collectgarbage("stop")
      local before_kb = heap_kb()
      assert(sim:step() == collision_tick)
      local delta_kb = heap_kb() - before_kb
      collectgarbage("restart")
      total_delta_kb = total_delta_kb + delta_kb

      local counts = {}
      for _, event in ipairs(sim:drain_events()) do
        counts[event.event_type] = (counts[event.event_type] or 0) + 1
      end
      assert.are.equal(3, counts[Protocol.EVENT_TYPES.DEATH])
      assert.are.equal(3, counts[Protocol.EVENT_TYPES.KILL])
      assert.are.equal(3, counts[Protocol.EVENT_TYPES.LEADERBOARD_DELTA])
      assert.are.equal(3, counts[Protocol.EVENT_TYPES.DROP])
      assert.are.same({}, sim:snapshot().snakes)
    end
    assert.is_true(
      total_delta_kb <= 0.5,
      "三头同拍互撞结算拍累计堆增长应接近 0 KB，实际 " .. tostring(total_delta_kb) .. " KB"
    )
  end)

  it("NPC 决策热路径在满员拾取物与放置物场景稳态零新增堆分配", function()
    local room = FullRoom.new({ npc_count = 20 })
    for _ = 1, 30 do
      room:step_npc_ai()
      room:drain_events()
    end
    collectgarbage("collect")
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = heap_kb()
    for _ = 1, 60 do
      room:step_npc_ai()
    end
    local delta_kb = heap_kb() - before_kb
    collectgarbage("restart")
    room:drain_events()
    assert.are.same({}, room:drain_events())
    assert.is_true(delta_kb <= 0.5,
      "NPC 决策稳态堆增长应接近 0 KB，实际 " .. tostring(delta_kb) .. " KB"
    )
  end)

  it("NPC AI 常规与新生批次仅在遇到首条候选时按需重建空间网格且不跨批次复用", function()
    local original_rebuild_snakes = SpatialGrid.rebuild_snakes
    local original_rebuild_pickups = SpatialGrid.rebuild_pickups
    local ops = {}
    local snakes_count = 0
    local pickups_count = 0

    local function reset_counts()
      ops = {}
      snakes_count = 0
      pickups_count = 0
    end

    local function count_npcs(snapshot)
      local total = 0
      for i = 1, #snapshot.snakes do
        if snapshot.snakes[i].kind == Protocol.ENTITY_KINDS.NPC then
          total = total + 1
        end
      end
      return total
    end

    SpatialGrid.rebuild_snakes = function(grid, state)
      snakes_count = snakes_count + 1
      ops[#ops + 1] = "snakes"
      return original_rebuild_snakes(grid, state)
    end
    SpatialGrid.rebuild_pickups = function(grid, state)
      pickups_count = pickups_count + 1
      ops[#ops + 1] = "pickups"
      return original_rebuild_pickups(grid, state)
    end

    local ok, err = pcall(function()
      -- 先以关闭 NPC 的空场确定非 NPC 阶段的蛇网格重建基数（避免耦合其他阶段是否跳过空放置物）。
      local no_npc_sim = Core.Simulation.new({ seed = 20261220, npc_enabled = false })
      reset_counts()
      assert.are.equal(1, no_npc_sim:step())
      assert.are.equal(0, pickups_count, "关闭 NPC 时不应执行拾取物网格重建")
      local base_snakes_count = snakes_count

      -- 1. 空场无真人无 NPC：常规批次与新生批次均跳过网格重建。
      local sim = Core.Simulation.new({ seed = 20261220 })
      reset_counts()
      assert.are.equal(1, sim:step())
      assert.are.equal(0, count_npcs(sim:snapshot()))
      assert.are.equal(0, pickups_count, "空场拍不应执行 NPC 拾取物网格重建")
      assert.are.equal(base_snakes_count, snakes_count, "空场拍 NPC 阶段不应额外重建蛇网格")

      -- 2. 首位真人选色入场并首次补位 50 条 NPC：常规批次跳过，新生批次仅重建一次。
      assert.is_true(sim:submit("solo-lazy-1", enter_room_message(1, "lazy-enter-1"), 2))
      assert.is_true(sim:submit("solo-lazy-1", select_color_message(2, "lazy-color-1", 1), 2))
      reset_counts()
      assert.are.equal(2, sim:step())
      assert.are.equal(50, count_npcs(sim:snapshot()))
      assert.are.equal(1, pickups_count, "首次补位拍应仅在新生批次首条候选处重建一次拾取物网格")
      assert.are.equal(base_snakes_count + 1, snakes_count, "首次补位拍 NPC 阶段应仅额外重建一次蛇网格")
      assert.are.equal("snakes", ops[#ops - 1])
      assert.are.equal("pickups", ops[#ops])

      -- 3. 稳态 50 条 NPC 存活、无新补位：常规批次重建一次，新生批次跳过。
      reset_counts()
      assert.are.equal(3, sim:step())
      assert.are.equal(50, count_npcs(sim:snapshot()))
      assert.are.equal(1, pickups_count, "稳态无新生拍应仅在常规批次首条候选处重建一次拾取物网格")
      assert.are.equal(base_snakes_count + 1, snakes_count, "稳态无新生拍 NPC 阶段应仅额外重建一次蛇网格")
      assert.are.equal("snakes", ops[#ops - 1])
      assert.are.equal("pickups", ops[#ops])

      -- 4. 保护期后发生 NPC 阵亡且同拍补位：常规批次与新生批次各自独立重建一次（不跨批次复用）。
      sim:drain_events()
      local saw_refill_tick = false
      for tick = 4, SPAWN_PROTECTION_TICKS + 40 do
        reset_counts()
        assert.are.equal(tick, sim:step())
        local saw_npc_death = false
        for _, event in ipairs(sim:drain_events()) do
          if event.event_type == Protocol.EVENT_TYPES.DEATH and event.account_id == nil then
            saw_npc_death = true
            break
          end
        end
        if saw_npc_death then
          saw_refill_tick = true
          assert.are.equal(50, count_npcs(sim:snapshot()))
          assert.are.equal(2, pickups_count, "原有 NPC 行动并同拍阵亡回补时，两批次应各独立重建一次网格")
          local paired_pickups = 0
          for idx = 2, #ops do
            if ops[idx] == "pickups" and ops[idx - 1] == "snakes" then
              paired_pickups = paired_pickups + 1
            end
          end
          assert.are.equal(2, paired_pickups, "每次 NPC 批次重建都应独立成对执行 snakes 与 pickups 重建")
          break
        end
      end
      assert.is_true(saw_refill_tick, "固定种子在保护期后窗口内应观测到 NPC 阵亡回补拍")

      -- 5. 100 真人满房无 NPC（开启 npc_enabled）：常规与新生批次均无候选，零次 NPC 网格重建。
      local full_sim = Core.Simulation.new({ seed = 20261220 })
      for i = 1, 100 do
        local account_id = "full-lazy-" .. tostring(i)
        assert.is_true(full_sim:submit(account_id, enter_room_message(1, account_id .. ":enter"), 1))
        assert.is_true(full_sim:submit(account_id, select_color_message(2, account_id .. ":color", (i % 12) + 1), 1))
      end
      reset_counts()
      assert.are.equal(1, full_sim:step())
      assert.are.equal(0, count_npcs(full_sim:snapshot()))
      assert.are.equal(0, pickups_count, "满房无 NPC 拍不应执行 NPC 拾取物网格重建")
      assert.are.equal(base_snakes_count, snakes_count, "满房无 NPC 拍 NPC 阶段不应额外重建蛇网格")
    end)

    SpatialGrid.rebuild_snakes = original_rebuild_snakes
    SpatialGrid.rebuild_pickups = original_rebuild_pickups
    if not ok then
      error(err, 0)
    end
  end)

  it("初始化阶段预分配空间网格、候选缓冲与蛇节网格索引，首拍复用同一网格", function()
    local room = FullRoom.new()
    local state = room.state
    local grid = assert(state.spatial_grid)
    assert.are.equal(grid, SpatialGrid.ensure(state))
    local cell_count = SpatialGrid.GRID_COLS * SpatialGrid.GRID_ROWS
    assert.are.equal(cell_count, #grid.head_head)
    assert.are.equal(cell_count, #grid.segment_head)
    assert.are.equal(cell_count, #grid.pickup_head)
    assert.are.equal(cell_count, #grid.placed_head)
    assert.are.equal(cell_count, #grid.perimeter_cells)
    assert.are.equal(Protocol.LIMITS.MAX_SNAKES, #grid.head_next)
    assert.are.equal(Protocol.LIMITS.MAX_PICKUPS, #grid.pickup_next)
    assert.are.equal(Protocol.LIMITS.MAX_PLACED, #grid.placed_next)
    assert.are.equal(Protocol.LIMITS.MAX_SNAKES, #grid.candidate_stamp)
    assert.are.equal(Protocol.LIMITS.MAX_SNAKES, #grid.candidate_slots)
    assert.are.equal(Protocol.LIMITS.MAX_SNAKES, #grid.head_death_flag)
    assert.are.equal(Protocol.LIMITS.MAX_SNAKES, #grid.head_best_distance_sq)
    assert.are.equal(Protocol.LIMITS.MAX_SNAKES, #grid.head_best_killer_id)
    assert.are.equal(Protocol.LIMITS.MAX_SNAKES, #grid.head_best_killer_slot)
    for i = 1, state.snake_capacity do
      local snake = state.snakes[i]
      assert.is_not_nil(snake.segment_grid_next)
      assert.are.equal(SpatialGrid.SEGMENT_STRIDE, #snake.segment_grid_next)
    end

    room:step()
    assert.are.equal(grid, state.spatial_grid)
    assert.are.equal(grid, SpatialGrid.ensure(state))
  end)

  it("同拍快照按收件人裁剪并读取最新账号数据，跨拍与跨模拟复用编码器时更新实体", function()
    local room = FullRoom.new()
    local encoder = Protocol.SnapshotEncoder.new()
    local function receive(source, seq, index)
      local account_id = source.account_ids[index]
      local wire = source:write_snapshot(seq, account_id, encoder)
      local message = assert(Protocol.decode(wire))
      assert.are.equal(seq, message.seq)
      assert.are.equal(account_id, message.local_player.account_id)
      local fresh = Protocol.SnapshotEncoder.new()
      fresh.decimals = encoder.decimals
      assert.is_true(wire == source:write_snapshot(seq, account_id, fresh), "复用后快照字节不一致，序号 " .. seq)
      return message
    end

    assert(room.sim:set_account_context("acc-1", { gold_beans = 17 }))
    local first = receive(room, 1, 1)
    assert.are.equal(17, first.local_player.gold_beans)
    local snake = assert(find_snake_by_account(first, "acc-1"))
    assert.are.equal(10, snake.score)
    assert.are.equal(1, #snake.segments)
    assert.is_nil(find_snake_by_account(first, "acc-100"))

    local neighbor = receive(room, 2, 2)
    assert.are.same(snake, find_snake_by_account(neighbor, "acc-1"))
    assert.are.equal(0, neighbor.local_player.gold_beans)
    local far = receive(room, 3, 100)
    assert.is_nil(find_snake_by_account(far, "acc-1"))
    assert.is_not_nil(find_snake_by_account(far, "acc-100"))
    assert(room.sim:set_account_context("acc-1", { gold_beans = 42 }))
    assert.are.equal(42, receive(room, 4, 1).local_player.gold_beans)

    local other = FullRoom.new({ segment_scores = { 80 } })
    local alternate = receive(other, 5, 1)
    assert.are.equal(first.tick, alternate.tick)
    local longer = assert(find_snake_by_account(alternate, "acc-1"))
    assert.are.equal(80, longer.score)
    assert.are.equal(8, #longer.segments)
    other:step()
    local moved = receive(other, 6, 2)
    assert.are.equal(first.tick + 1, moved.tick)
    assert.are.equal(-87.667, find_snake_by_account(moved, "acc-1").x_m)
    encoder.decimals = 0
    assert.are.equal(-88, find_snake_by_account(receive(other, 7, 1), "acc-1").x_m)
    encoder.decimals = Protocol.SNAPSHOT.POSITION_DECIMALS
    assert.are.same(snake, find_snake_by_account(receive(room, 8, 1), "acc-1"))
  end)

  it("同拍退房导致炮台移入地雷原槽位时，下一个收件人仍收到正确的炮台", function()
    local room = FullRoom.new()
    local encoder = Protocol.SnapshotEncoder.new()
    local before = assert(Protocol.decode(room:write_snapshot(1, "acc-81", encoder)))
    assert.are.equal(1, before.placed[1].owner_id)
    assert.are.equal(Protocol.PLACED_KINDS.DISGUISE_MINE, before.placed[2].kind)
    assert.are.equal(2, before.placed[3].owner_id)
    assert.is_true(room.sim:leave("acc-1"))
    local after = assert(Protocol.decode(room:write_snapshot(2, "acc-92", encoder)))
    assert.are.equal(before.tick, after.tick)
    assert.are.equal(Protocol.PLACED_KINDS.AUTO_TURRET, after.placed[1].kind)
    assert.are.same(before.placed[3], after.placed[1])
    for _, placed in ipairs(after.placed) do
      assert.are_not.equal(1, placed.owner_id)
    end
  end)

  it("跨拍给两个收件人编码长短蛇时，预热后 20 份快照的额外分配合计不超过 8 KiB", function()
    local room = FullRoom.new()
    local encoder = Protocol.SnapshotEncoder.new()
    assert.is_string(room:write_snapshot(1, nil, encoder))
    assert.is_string(room:write_snapshot(2, room.account_ids[1], encoder))
    collectgarbage("collect")
    collectgarbage("collect")
    collectgarbage("stop")
    local growth_kb = 0
    local total_bytes = 0
    local non_string_count = 0
    for batch = 1, 10 do
      room:step()
      local before_kb = heap_kb()
      for index = 1, 2 do
        local wire = room:write_snapshot(2 * batch + index, room.account_ids[index], encoder)
        if type(wire) == "string" then
          total_bytes = total_bytes + #wire
        else
          non_string_count = non_string_count + 1
        end
      end
      growth_kb = growth_kb + (heap_kb() - before_kb)
    end
    collectgarbage("restart")
    assert.are.equal(0, non_string_count, "快照编码每帧都必须返回线格式字符串")
    local wire_kb = total_bytes / KB
    local budget_kb = wire_kb + 8
    assert.is_true(
      growth_kb <= budget_kb,
      "快照编码堆增长应主要来自最终字符串，实际 " .. tostring(growth_kb)
        .. " KiB，预算 " .. tostring(budget_kb) .. " KiB"
    )
  end)

  it("客户端帧路径插值与实体描述同步稳态零新增堆分配", function()
    local room = FullRoom.new()
    local encoder = Protocol.SnapshotEncoder.new()
    local local_account_id = room.account_ids[1]
    local wire = room:write_snapshot(1, local_account_id, encoder)
    local message = assert(Protocol.decode(wire))
    local factory = NoAllocVisualFactory.new()
    local arena_view = ArenaViewApi.ArenaView.new({
      local_account_id = local_account_id,
      factory = factory,
    })
    assert.is_true(arena_view:receive_message(message))
    for _ = 1, CLIENT_WARMUP_FRAMES do
      arena_view:advance(1 / 60)
    end
    assert.is_true(factory.create_count > 0, "帧性能夹具必须创建实体渲染句柄")
    assert.is_true(factory.update_count > 0, "预热必须实际执行实体描述同步")
    collectgarbage("collect")
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = heap_kb()
    local updates_before = factory.update_count
    for _ = 1, CLIENT_MEASURED_FRAMES do
      arena_view:advance(1 / 60)
    end
    local updates_after = factory.update_count
    local delta_kb = heap_kb() - before_kb
    collectgarbage("restart")
    assert.is_true(updates_after > updates_before, "计量帧必须实际执行实体描述同步")
    assert.is_true(
      delta_kb <= 0.5,
      "客户端帧路径稳态堆增长应接近 0 KB，实际 " .. tostring(delta_kb) .. " KB"
    )
  end)
end)

describe("宿主快照广播定标行为", function()
  local fake

  before_each(function()
    fake = HH.new_fake_host()
    fake:install()
  end)

  after_each(function()
    ServerApp.Host.dispose()
    ClientApp.Bootstrap.dispose()
    fake:uninstall()
  end)

  it("宿主按协议配置的 10 Hz 节拍广播快照，而不是每 tick 发送", function()
    local snapshots = {}
    fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent:Connect(function(wire)
      snapshots[#snapshots + 1] = assert(Protocol.decode(wire))
    end)
    assert.is_true(ServerApp.Host.mount())
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(0, #snapshots)
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(0, #snapshots)
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(1, #snapshots)
    assert.are.equal(Protocol.SNAPSHOT.INTERVAL_TICKS, snapshots[1].tick)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.are.equal(2, #snapshots)
    assert.are.equal(Protocol.SNAPSHOT.INTERVAL_TICKS * 2, snapshots[2].tick)
  end)

  it("客户端快照按本地蛇头裁剪实体并保留本地玩家", function()
    local snapshots = {}
    fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent:Connect(function(wire)
      snapshots[#snapshots + 1] = assert(Protocol.decode(wire))
    end)
    assert.is_true(ServerApp.Host.mount())
    fake:remote(Protocol.CHANNELS.COMMAND):FireServer(assert(Protocol.encode(
      enter_room_message(1, "clip-enter")
    )))
    fake:remote(Protocol.CHANNELS.COMMAND):FireServer(assert(Protocol.encode(
      select_color_message(2, "clip-color", 3)
    )))
    for _ = 1, Protocol.SNAPSHOT.INTERVAL_TICKS * 4 do
      fake:advance_time(FIXED_STEP_S)
    end
    local snapshot = snapshots[#snapshots]
    assert.is_not_nil(snapshot)
    local local_snake = nil
    for i = 1, #snapshot.snakes do
      if snapshot.snakes[i].account_id == "acc-1" then
        local_snake = snapshot.snakes[i]
        break
      end
    end
    assert.is_not_nil(local_snake)
    local radius_m = Protocol.SNAPSHOT.CLIP_RADIUS_M + (Protocol.SNAPSHOT.CLIP_HYSTERESIS_M or 0) + 0.01
    local radius_sq = radius_m * radius_m
    for i = 1, #snapshot.snakes do
      local snake = snapshot.snakes[i]
      if snake.account_id ~= "acc-1" then
        local dx_m = snake.x_m - local_snake.x_m
        local dy_m = snake.y_m - local_snake.y_m
        local in_range = dx_m * dx_m + dy_m * dy_m <= radius_sq
        for j = 1, #snake.segments do
          local sx_m = snake.segments[j].x_m - local_snake.x_m
          local sy_m = snake.segments[j].y_m - local_snake.y_m
          if sx_m * sx_m + sy_m * sy_m <= radius_sq then
            in_range = true
            break
          end
        end
        assert.is_true(in_range, "裁剪后的非本地蛇必须位于裁剪半径内")
      end
    end
    for i = 1, #snapshot.pickups do
      local pickup = snapshot.pickups[i]
      local dx_m = pickup.x_m - local_snake.x_m
      local dy_m = pickup.y_m - local_snake.y_m
      assert.is_true(dx_m * dx_m + dy_m * dy_m <= radius_sq, "裁剪后的拾取物必须位于裁剪半径内")
    end
  end)

  it("快照裁剪保留近处实体和仅蛇尾落在半径边界的蛇，并剔除远处实体", function()
    local radius_m = Protocol.SNAPSHOT.CLIP_RADIUS_M
    local sim = Core.Simulation.new({
      npc_enabled = false,
      rng = scripted_rng({
        -- 第 6 拍与第 12 拍生成近处与远处自然拾取物（权重 1 = Food1，错开蛇头避免出生即被拾取）
        1, 4, 0,
        1, radius_m + 15, 10,
        -- 第 13 拍依次出生本地蛇、近处蛇、远处蛇和仅蛇尾入圈的蛇
        0, 0, 0,
        0, radius_m - 5, 0,
        0, radius_m + 15, 0,
        0, radius_m + 8, 0,
      }),
    })
    for _ = 1, NATURAL_SPAWN_INTERVAL_TICKS * 2 do
      sim:step()
    end
    local spawn_tick = NATURAL_SPAWN_INTERVAL_TICKS * 2 + 1
    assert(sim:submit("acc-local", enter_room_message(1, "clip-local-enter"), spawn_tick))
    assert(sim:submit("acc-local", select_color_message(2, "clip-local-color", 1), spawn_tick))
    assert(sim:submit("acc-near", enter_room_message(1, "clip-near-enter"), spawn_tick))
    assert(sim:submit("acc-near", select_color_message(2, "clip-near-color", 2), spawn_tick))
    assert(sim:submit("acc-far", enter_room_message(1, "clip-far-enter"), spawn_tick))
    assert(sim:submit("acc-far", select_color_message(2, "clip-far-color", 3), spawn_tick))
    assert(sim:set_account_context("acc-tail", { permanent_levels = { SNAKE_BODY = 7 } }))
    assert(sim:submit("acc-tail", enter_room_message(1, "clip-tail-enter"), spawn_tick))
    assert(sim:submit("acc-tail", select_color_message(2, "clip-tail-color", 4), spawn_tick))
    sim:step()

    local full_snapshot = sim:snapshot()
    local local_snake = assert(find_snake_by_account(full_snapshot, "acc-local"))
    local near_snake = assert(find_snake_by_account(full_snapshot, "acc-near"))
    local far_snake = assert(find_snake_by_account(full_snapshot, "acc-far"))
    assert.are.equal(2, #full_snapshot.pickups)
    local near_pickup = full_snapshot.pickups[1]
    local far_pickup = full_snapshot.pickups[2]

    local encoder = Protocol.SnapshotEncoder.new()
    local wire = sim:write_snapshot_wire(1, "acc-local", encoder)
    local snapshot = assert(Protocol.decode(wire))
    local snake_ids = {}
    for i = 1, #snapshot.snakes do
      snake_ids[snapshot.snakes[i].entity_id] = true
    end
    assert.is_true(snake_ids[local_snake.entity_id], "本地蛇头必须保留")
    assert.is_true(snake_ids[near_snake.entity_id], "确定性近处蛇头必须保留")
    assert.is_nil(snake_ids[far_snake.entity_id], "确定性远处蛇头必须剔除")
    local tail_only = assert(find_snake_by_account(snapshot, "acc-tail"))
    assert.are.equal(radius_m + 8, tail_only.x_m)
    assert.are.equal(8, #tail_only.segments)
    assert.are.equal(radius_m, tail_only.segments[8].x_m)

    local pickup_ids = {}
    for i = 1, #snapshot.pickups do
      pickup_ids[snapshot.pickups[i].entity_id] = true
    end
    assert.is_true(#snapshot.pickups > 0, "裁剪快照必须包含近处拾取物")
    assert.is_true(pickup_ids[near_pickup.entity_id], "确定性近处拾取物必须保留")
    assert.is_nil(pickup_ids[far_pickup.entity_id], "确定性远处拾取物必须剔除")
  end)

  it("复活等待快照以死亡坐标裁剪并移除本地蛇", function()
    local sim = Core.Simulation.new({
      npc_enabled = false,
      gm_enabled = true,
      rng = scripted_rng({
        -- 本地蛇沿东墙向南前进至 (99.5, -18.5) 时触发阵亡
        0, 88, 0,
        -- 近处蛇沿 +X 行进 90 拍后约在 (60, -20)，距死亡点约 40 m < 50 m
        0, 30, -20,
        -- 远处蛇沿 -X 行进，距死亡点超过 150 m > 50 m
        math.pi, -40, -20,
      }),
    })
    assert(sim:submit("acc-local", enter_room_message(1, "rev-local-enter"), 1))
    assert(sim:submit("acc-local", select_color_message(2, "rev-local-color", 1), 1))
    assert(sim:submit("acc-near", enter_room_message(1, "rev-near-enter"), 1))
    assert(sim:submit("acc-near", select_color_message(2, "rev-near-color", 2), 1))
    assert(sim:submit("acc-far", enter_room_message(1, "rev-far-enter"), 1))
    assert(sim:submit("acc-far", select_color_message(2, "rev-far-color", 3), 1))
    sim:step()

    local initial = sim:snapshot()
    local local_entity_id = assert(find_snake_by_account(initial, "acc-local")).entity_id
    local near_entity_id = assert(find_snake_by_account(initial, "acc-near")).entity_id
    local far_entity_id = assert(find_snake_by_account(initial, "acc-far")).entity_id

    local Helpers = require("tests.support.arena_test_helpers")
    Helpers.kill_at(sim, "acc-local", SPAWN_PROTECTION_TICKS + 1)
    local waiting_full = sim:snapshot("acc-local")
    assert.is_not_nil(waiting_full.local_player.revive)
    assert.is_number(waiting_full.local_player.revive.death_x_m)
    assert.is_number(waiting_full.local_player.revive.death_y_m)
    assert.is_not_nil(find_snake_by_account(waiting_full, "acc-near"))
    assert.is_not_nil(find_snake_by_account(waiting_full, "acc-far"))

    local encoder = Protocol.SnapshotEncoder.new()
    local wire = sim:write_snapshot_wire(1, "acc-local", encoder)
    local snapshot = assert(Protocol.decode(wire))
    local snake_ids = {}
    for i = 1, #snapshot.snakes do
      snake_ids[snapshot.snakes[i].entity_id] = true
    end
    assert.is_nil(snake_ids[local_entity_id], "复活等待期间本地蛇必须不存在")
    assert.is_true(snake_ids[near_entity_id], "死亡坐标附近的其他蛇必须保留")
    assert.is_nil(snake_ids[far_entity_id], "死亡坐标远处的其他蛇必须剔除")
  end)
end)

describe("客户端尾部尖峰确定性回归", function()
  local FakeHost = require("tests.support.fake_host")
  local FakeWorld = require("tests.support.fake_world")
  local Helpers = require("tests.support.arena_test_helpers")

  it("满载快照线格式解码就地归一化，堆分配倍率不超过 4.5x 且保留严格语义", function()
    local room = FullRoom.new({ segment_scores = { 80, 60, 50, 40, 30 } })
    local encoder = Protocol.SnapshotEncoder.new()
    local wire = room:write_snapshot(1, room.account_ids[1], encoder)
    assert.is_true(#wire >= 4096, "满载快照线格式应达到真实多蛇体积")

    local decoded = assert(Protocol.decode(wire))
    assert.is_nil(getmetatable(decoded), "解码结果顶层不得残留 wire 元表")
    assert.is_nil(getmetatable(decoded.snakes), "解码结果数组不得残留 wire 元表")
    assert.are.same(assert(Protocol.validate_message(decoded)), decoded)

    -- 转义字符与非法控制字符边界契约仍严格有效
    local escaped_msg = assert(Protocol.decode(assert(Protocol.encode(
      Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 9, {
        request_id = "esc-1", action = "note", text = 'line1\n"quoted"\\slash',
      })
    ))))
    assert.are.equal('line1\n"quoted"\\slash', escaped_msg.text)
    local bad, bad_err = Protocol.decode('{"version":4,"channel":"snake:command","type":"enter_room","seq":1,"request_id":"bad\nctrl"}')
    assert.is_nil(bad)
    assert.are.equal(Protocol.ERRORS.MALFORMED_WIRE, bad_err)

    -- 预热 2 次排除首次字符串驻留后连续解码 20 份快照（修前约 12.3x，修后约 3.4x）。
    for _ = 1, 2 do assert(Protocol.decode(wire)) end
    collectgarbage("collect")
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = heap_kb()
    local iterations = 20
    for _ = 1, iterations do
      assert(Protocol.decode(wire))
    end
    local growth_kb = heap_kb() - before_kb
    collectgarbage("restart")

    local per_snap_kb = growth_kb / iterations
    local wire_kb = #wire / KB
    local ratio = per_snap_kb / wire_kb
    assert.is_true(
      ratio <= 4.5,
      string.format("快照解码单次分配倍率超标：%.2fx（%.2f KiB / %.2f KiB，阈值 <= 4.5x）", ratio, per_snap_kb, wire_kb)
    )
  end)

  it("只读 Vector3 宿主下稳态移动实体零冗余 Scale 写入且 Vector3 分配减半", function()
    local fake = FakeHost.new()
    fake:install()
    local world, restore_world = FakeWorld.install(fake)
    local v3_calls, pos_writes, scale_writes = 0, 0, 0
    local orig_v3 = _G.Vector3
    _G.Vector3 = {
      New = function(x, y, z)
        v3_calls = v3_calls + 1
        return setmetatable({}, {
          __index = { x = x, y = y, z = z },
          __newindex = function() error("Vector3 component is read-only") end,
        })
      end,
    }
    world.on_write = function(_, key)
      if key == "Position" then
        pos_writes = pos_writes + 1
      elseif key == "Scale" then
        scale_writes = scale_writes + 1
      end
    end

    local ok, err = pcall(function()
      local factory = assert(ClientApp.Bootstrap.create_visual_factory())
      local handles = {}
      local count = 40
      for i = 1, count do
        handles[i] = assert(factory:create({
          kind = "SnakeSegment", mesh_id = "official://mesh/59274",
          x_m = i * 0.5, y_m = 0, diameter_m = 1.0, height_m = 0.5,
        }))
      end

      -- 清零初始创建计数，进入 30 帧等直径纯平移稳态窗口。
      v3_calls, pos_writes, scale_writes = 0, 0, 0
      local frames = 30
      for f = 1, frames do
        for i = 1, count do
          handles[i]:update({
            kind = "SnakeSegment", mesh_id = "official://mesh/59274",
            x_m = i * 0.5 + f * 0.2, y_m = f * 0.1, diameter_m = 1.0, height_m = 0.5,
          })
        end
      end
      local expected_updates = count * frames
      assert.are.equal(expected_updates, pos_writes, "每帧位移应精确写入一次 Position")
      assert.are.equal(0, scale_writes, "尺寸未变时不得重复写入 Scale")
      assert.are.equal(expected_updates, v3_calls, "只读 Vector3 仅应为变动的 Position 构造，不得为不变 Scale 分配")

      -- 尺寸真实变化时必须立即同步 Scale。
      handles[1]:update({
        kind = "SnakeSegment", mesh_id = "official://mesh/59274",
        x_m = 10, y_m = 10, diameter_m = 1.5, height_m = 0.75,
      })
      assert.are.equal(1, scale_writes, "实体直径变化后必须写入一次 Scale")

      for i = 1, count do handles[i]:destroy() end
      factory:dispose()
    end)

    _G.Vector3 = orig_v3
    restore_world()
    fake:uninstall()
    if not ok then error(err, 0) end
  end)

  it("时间切片后台预热按单帧预算填充高频对象池，20 颗 Food10 爆豆与 15 节蛇身突发零 pool_miss", function()
    local fake = FakeHost.new()
    fake:install()
    local world, restore_world = FakeWorld.install(fake)
    -- 通过标准引擎方法 World:GetServerTime 提供模拟墙钟：每次 CreateUnit 推进 3ms（> 2.5ms 单帧预算）。
    local clock_s = 10.0
    local orig_create = _G.World.CreateUnit
    _G.World.GetServerTime = function() return clock_s end
    _G.World.CreateUnit = function(w, ut, vals)
      clock_s = clock_s + 0.003
      return orig_create(w, ut, vals)
    end

    local ok, err = pcall(function()
      assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
      local fac = assert(ClientApp.Bootstrap.create_visual_factory())
      assert.is_true(ClientApp.Bootstrap.attach_visual_factory(fac))

      local snap_remote = fake:remote(Protocol.CHANNELS.SNAPSHOT)
      local function push_snap(seq, tick, snakes, pickups)
        snap_remote:FireAllClients(assert(Protocol.encode_envelope(
          Helpers.make_snapshot({ seq = seq, tick = tick, snakes = snakes, pickups = pickups })
        )))
      end

      -- 首帧建立 1 条基础蛇激活世界渲染管线
      local hero = Helpers.make_snake({ entity_id = 1, account_id = "acc-1", x_m = 0, y_m = 0 })
      push_snap(1, 3, { hero }, {})
      local prev_total = assert(ClientApp.Bootstrap.telemetry()).total_create_unit_count

      -- 连续 405 帧空闲健康帧：受 2.5ms 预算约束，每帧预热至多创建 1 个 RenderUnit，覆盖全量 396 项预热。
      local max_per_frame_creates = 0
      for _ = 1, 405 do
        fake:advance_frame(1 / 60)
        local now_total = assert(ClientApp.Bootstrap.telemetry()).total_create_unit_count
        local delta = now_total - prev_total
        if delta > max_per_frame_creates then max_per_frame_creates = delta end
        prev_total = now_total
      end
      assert.are.equal(1, max_per_frame_creates, "单帧耗时超过预算时预热必须严格切片为每帧至多 1 个")
      local pre_burst = assert(ClientApp.Bootstrap.telemetry())
      assert.is_true(pre_burst.pool_size >= 380, "预热完成后对象池应就绪高频与技能库存，实际 " .. tostring(pre_burst.pool_size))

      -- 模拟大蛇阵亡瞬间爆出 20 颗 Food10 + 22 颗自然 Food1 + 15 节新敌蛇身同时入镜
      local burst_pickups = {}
      for i = 1, 20 do
        burst_pickups[i] = {
          entity_id = 500 + i, pickup_kind = Protocol.PICKUP_KINDS.FOOD10,
          x_m = 2 + i * 0.5, y_m = 2, pool = Protocol.PICKUP_POOLS.DROP,
        }
      end
      for i = 1, 22 do
        burst_pickups[20 + i] = {
          entity_id = 600 + i, pickup_kind = Protocol.PICKUP_KINDS.FOOD1,
          x_m = -2 - i * 0.5, y_m = -2, pool = Protocol.PICKUP_POOLS.NATURAL,
        }
      end
      local segs = {}
      for i = 1, 15 do segs[i] = { x_m = -2 - i * 0.6, y_m = 3 } end
      local enemy = Helpers.make_snake({
        entity_id = 2, kind = Protocol.ENTITY_KINDS.NPC, x_m = -2, y_m = 3, segments = segs,
      })
      push_snap(2, 6, { hero, enemy }, burst_pickups)
      fake:advance_frame(1 / 60)

      local after_burst = assert(ClientApp.Bootstrap.telemetry())
      assert.are.equal(
        pre_burst.pool_misses, after_burst.pool_misses,
        "预热后 20 颗 Food10 爆豆 + 22 颗自然 Food1 + 15 节蛇身突发应 0 pool_miss"
      )
      assert.is_true(
        (after_burst.pool_hits - pre_burst.pool_hits) >= 58,
        "突发 58 个高频实体应全部命中对象池"
      )
      assert.are.equal(0, after_burst.pool_evicts, "提升容量至 416 后预热与突发不得触发池驱逐")

      assert.is_true(ClientApp.Bootstrap.dispose())
      assert.are.equal(#world.created, world.destroy_count, "dispose 后全部预热与活跃 RenderUnit 必须零泄漏销毁")
    end)

    restore_world()
    fake:uninstall()
    if not ok then error(err, 0) end
  end)

  it("视野瞬切全量替换同 mesh 实体时先回收入池再借池创建，空池场景零新增 pool_miss", function()
    local fake = FakeHost.new()
    fake:install()
    local world, restore_world = FakeWorld.install(fake)

    local ok, err = pcall(function()
      assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
      local fac = assert(ClientApp.Bootstrap.create_visual_factory())
      assert.is_true(ClientApp.Bootstrap.attach_visual_factory(fac))

      local snap_remote = fake:remote(Protocol.CHANNELS.SNAPSHOT)
      local function make_food10_batch(id_base, x_offset)
        local list = {}
        for i = 1, 25 do
          list[i] = {
            entity_id = id_base + i, pickup_kind = Protocol.PICKUP_KINDS.FOOD10,
            x_m = x_offset + i * 0.5, y_m = 0, pool = Protocol.PICKUP_POOLS.DROP,
          }
        end
        return list
      end

      -- 首视野 25 颗 Food10（空池，未启用预热，全部新建 25 个 RenderUnit）
      snap_remote:FireAllClients(assert(Protocol.encode_envelope(
        Helpers.make_snapshot({ seq = 1, tick = 3, snakes = {}, pickups = make_food10_batch(100, 0) })
      )))
      local after_first = assert(ClientApp.Bootstrap.telemetry())
      assert.are.equal(25, after_first.total_create_unit_count)
      assert.are.equal(0, after_first.pool_size)

      -- 视野瞬切到另一片区域：旧 25 颗全部离镜、新 25 颗全部入镜。
      -- Sweep-before-Create 须先回收旧 25 颗入池，再借池复用，0 新增 CreateUnit / 0 pool_miss。
      snap_remote:FireAllClients(assert(Protocol.encode_envelope(
        Helpers.make_snapshot({ seq = 2, tick = 6, snakes = {}, pickups = make_food10_batch(200, 40) })
      )))
      local after_swap = assert(ClientApp.Bootstrap.telemetry())
      assert.are.equal(
        after_first.pool_misses, after_swap.pool_misses,
        "视野瞬切全替换应先回收旧实体入池再复用，不得产生新增 pool_miss"
      )
      assert.are.equal(25, after_swap.total_create_unit_count)
      assert.are.equal(25, after_swap.pool_hits)

      assert.is_true(ClientApp.Bootstrap.dispose())
      assert.are.equal(#world.created, world.destroy_count)
    end)

    restore_world()
    fake:uninstall()
    if not ok then error(err, 0) end
  end)

  it("帧循环内快照仅做结构增删、积压多条快照合批同步，且视野外 30Hz PICKUP 事件零全量更新", function()
    local fake = FakeHost.new()
    fake:install()
    local world, restore_world = FakeWorld.install(fake)

    local ok, err = pcall(function()
      local factory = NoAllocVisualFactory.new()
      assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
      assert.is_true(ClientApp.Bootstrap.attach_visual_factory(factory))

      local snap_remote = fake:remote(Protocol.CHANNELS.SNAPSHOT)
      local ev_remote = fake:remote(Protocol.CHANNELS.EVENT)
      local hero = Helpers.make_snake({
        entity_id = 1, account_id = "acc-1", x_m = 0, y_m = 0,
        segments = { { x_m = -1, y_m = 0 }, { x_m = -2, y_m = 0 } },
      })
      local visible_pickups = {}
      for i = 1, 10 do
        visible_pickups[i] = {
          entity_id = 100 + i, pickup_kind = Protocol.PICKUP_KINDS.FOOD1,
          x_m = 3 + i, y_m = 1, pool = Protocol.PICKUP_POOLS.NATURAL,
        }
      end
      snap_remote:FireAllClients(assert(Protocol.encode_envelope(
        Helpers.make_snapshot({ seq = 1, tick = 3, snakes = { hero }, pickups = visible_pickups })
      )))
      fake:advance_frame(1 / 60)

      -- 1) 进入帧循环后收到单条结构不变的快照：structure_only 应跳过全部已有实体的重复 update。
      local updates_before_single = factory.update_count
      snap_remote:FireAllClients(assert(Protocol.encode_envelope(
        Helpers.make_snapshot({
          seq = 2, tick = 6,
          snakes = { Helpers.make_snake({
            entity_id = 1, account_id = "acc-1", x_m = 0.4, y_m = 0,
            segments = { { x_m = -0.6, y_m = 0 }, { x_m = -1.6, y_m = 0 } },
          }) },
          pickups = visible_pickups,
        })
      )))
      assert.are.equal(
        updates_before_single, factory.update_count,
        "帧循环内单条快照到达时已有实体应跳过重复 update，交由同帧 advance 统一刷新"
      )

      -- 2) 视野外 NPC 拾取事件（pickup_id 不在当前可见拾取物中）：20 次事件不得触发实体渲染全量 update。
      local updates_before_ev = factory.update_count
      for k = 1, 20 do
        local ev_msg = assert(Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, 10 + k, {
          events = { {
            event_type = Protocol.EVENT_TYPES.PICKUP, tick = 6 + k, entity_id = 99,
            pickup_id = 9000 + k, pickup_kind = Protocol.PICKUP_KINDS.FOOD1,
            x_m = 80, y_m = 80, score_delta = 1,
          } },
        }))
        ev_remote:FireAllClients(assert(Protocol.encode_envelope(ev_msg)))
      end
      assert.are.equal(
        updates_before_ev, factory.update_count,
        "视野外 PICKUP 事件不得触发 entity_renderer 全量 update"
      )
      assert.are.equal(10, #ClientApp.Bootstrap.view().pickups)

      -- 3) 帧内积压 10 条连续快照（经相机属性回调在 in_frame 期间灌入通道）：帧出口合批仅同步一次。
      local injected = false
      local orig_cam = _G.World.CurrentCamera
      local cam_proxy = setmetatable({}, {
        __index = orig_cam,
        __newindex = function(_, key, val)
          orig_cam[key] = val
          if key == "Pitch" and not injected then
            injected = true
            for s = 3, 12 do
              local moved = Helpers.make_snake({
                entity_id = 1, account_id = "acc-1", x_m = s * 0.5, y_m = 0,
                segments = { { x_m = s * 0.5 - 1, y_m = 0 }, { x_m = s * 0.5 - 2, y_m = 0 } },
              })
              snap_remote:FireAllClients(assert(Protocol.encode_envelope(
                Helpers.make_snapshot({ seq = s, tick = s * 3, snakes = { moved }, pickups = visible_pickups })
              )))
            end
          end
        end,
      })
      _G.World.CurrentCamera = cam_proxy

      local updates_before_burst = factory.update_count
      fake:advance_frame(1 / 60)
      local burst_updates = factory.update_count - updates_before_burst
      assert.is_true(injected, "应通过帧内回调成功注入 10 条积压快照")
      assert.are.equal(36, ClientApp.Bootstrap.view().latest_tick, "合批后视图必须推进至最新第 12 条快照")
      assert.is_true(
        burst_updates <= 32,
        "10 条积压快照应合批渲染，实际 update 次数过多: " .. tostring(burst_updates)
      )

      assert.is_true(ClientApp.Bootstrap.dispose())
    end)

    assert(world ~= nil)
    restore_world()
    fake:uninstall()
    if not ok then error(err, 0) end
  end)
end)
