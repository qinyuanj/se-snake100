-- L4 白盒不变量：NPC 自身接触判定几何/边界优先级/双门控与槽位复位（公开整房流程无法低成本构造这些精确布局）。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FullRoom = require("tests.support.full_room")
local H = require("tests.support.arena_test_helpers")

local Config = Kernel.Config
local HALF_W = Config.ARENA.WIDTH_M / 2
local SELF_HITBOX_RADIUS_M = Config.SNAKE.BASE_DIAMETER_M * Config.SNAKE.COLLISION_HITBOX_SCALE
-- 独立固定拍数：0.5s 冷却在 30Hz 下为 15 拍，不依赖被测字段推进循环。
local COOLDOWN_TICKS = 15

local function new_room_with_npc()
  local room = FullRoom.new({ npc_count = 1 })
  local state = room.state
  for slot = 1, state.snake_capacity do
    local snake = state.snakes[slot]
    if snake ~= nil and snake.in_use and snake.kind == Protocol.ENTITY_KINDS.NPC then
      return room, state, slot, snake
    end
  end
  error("FullRoom 未生成 NPC")
end

local function place_geometry(npc, x_m, y_m, heading_rad, segments)
  npc.x_m, npc.y_m, npc.heading_rad = x_m, y_m, heading_rad
  npc.segment_count = #segments
  for i = 1, #segments do
    npc.segment_x_m[i], npc.segment_y_m[i] = segments[i][1], segments[i][2]
  end
end

local function near(x, y)
  return { x, y }
end

local function body_contact_at(tail_x, tail_y)
  return { near(0, 0), near(0, 0), near(0, 0), near(tail_x, tail_y) }
end

local function body_clear()
  return body_contact_at(5, 0)
end

local function assert_untriggered(npc)
  assert.is_false(npc.ai_self_turn_active)
  assert.is_true(npc.ai_self_turn_armed)
  assert.are.equal(0, npc.ai_self_turn_cooldown_ticks)
end

describe("server.arena.npc 白盒不变量：自身接触右转边界", function()
  it("仅检测存活 NPC 蛇头与第 4 节及以后蛇身，按 SNAKE_HITBOX_SCALE 闭边界判定，短蛇与前 3 节不误触", function()
    local room, _, _, npc = new_room_with_npc()
    local head_x, head_y, heading = 0, 0, 0
    place_geometry(npc, head_x, head_y, heading, {
      near(0.01, 0), near(0.02, 0), near(0.03, 0), near(SELF_HITBOX_RADIUS_M + 0.0005, 0),
    })
    room:step_npc_ai()
    assert_untriggered(npc)
    assert.is_not_nil(npc.ai_self_turn_target_rad)
    place_geometry(npc, head_x, head_y, heading, {
      near(0.01, 0), near(0.02, 0), near(0.03, 0), near(SELF_HITBOX_RADIUS_M - 0.0005, 0),
    })
    room:step_npc_ai()
    assert.is_true(npc.ai_self_turn_active)
    assert.is_false(npc.ai_self_turn_armed)
    assert.are.equal(COOLDOWN_TICKS, npc.ai_self_turn_cooldown_ticks)
    assert.is_near(-math.pi / 2, npc.ai_self_turn_target_rad, 1e-9)
    assert.is_near(math.cos(-math.pi / 2), math.cos(npc.target_heading_rad), 1e-12)

    -- 头部与第 4 节中心距离恰等于双倍头半径阈值仍属闭边界，必须触发。
    local room3, _, _, npc3 = new_room_with_npc()
    place_geometry(npc3, head_x, head_y, heading, {
      near(0.01, 0), near(0.02, 0), near(0.03, 0), near(SELF_HITBOX_RADIUS_M, 0),
    })
    room3:step_npc_ai()
    assert.is_true(npc3.ai_self_turn_active)
    assert.are.equal(COOLDOWN_TICKS, npc3.ai_self_turn_cooldown_ticks)

    local room2, _, _, npc2 = new_room_with_npc()
    place_geometry(npc2, 0, 0, 0, { near(0.01, 0), near(0.02, 0), near(0.03, 0) })
    room2:step_npc_ai()
    assert_untriggered(npc2)
    place_geometry(npc2, 0, 0, 0, { near(0.01, 0), near(0.02, 0), near(0.03, 0), near(5, 0) })
    room2:step_npc_ai()
    assert_untriggered(npc2)
  end)

  it("距边界 < 5 m 回场与触边转向优先于自身接触右转，并在持续右转中进入边界区时取消右转", function()
    local room, _, _, npc = new_room_with_npc()
    local heading = 0.25
    place_geometry(npc, HALF_W - 4, 0, heading, { near(HALF_W - 4.9, 0), near(HALF_W - 4.9, 0.1), near(HALF_W - 4.9, 0.2), near(HALF_W - 4.1, 0) })
    room:step_npc_ai()
    assert_untriggered(npc)
    assert.is_near(math.pi, npc.target_heading_rad, 1e-9)
    place_geometry(npc, 0, 0, heading, body_contact_at(0.9, 0))
    room:step_npc_ai()
    assert.is_true(npc.ai_self_turn_active)
    assert.is_near(heading - math.pi / 2, npc.ai_self_turn_target_rad, 1e-9)
    place_geometry(npc, HALF_W - 4, 0, heading, { near(HALF_W - 4.9, 0), near(HALF_W - 4.9, 0.1), near(HALF_W - 4.9, 0.2), near(HALF_W - 4.1, 0) })
    room:step_npc_ai()
    assert.is_false(npc.ai_self_turn_active)
    assert.is_near(math.pi, npc.target_heading_rad, 1e-9)
  end)

  it("触发时清除并冻结拾取目标，脱离接触且满 15 tick 冷却双门控后才重装并再次触发", function()
    local room, _, _, npc = new_room_with_npc()
    local heading = 0.5
    npc.ai_target_id, npc.ai_target_slot, npc.ai_target_is_placed = 999, 7, true
    place_geometry(npc, 0, 0, heading, body_contact_at(0.9, 0))
    room:step_npc_ai()
    assert.is_true(npc.ai_self_turn_active)
    assert.is_false(npc.ai_self_turn_armed)
    assert.are.equal(COOLDOWN_TICKS, npc.ai_self_turn_cooldown_ticks)
    assert.are.equal(0, npc.ai_target_id)
    assert.are.equal(0, npc.ai_target_slot)
    assert.is_false(npc.ai_target_is_placed)
    local locked = npc.ai_self_turn_target_rad

    -- 模拟右转完成：朝向抵达锁存目标；脱离接触但冷却未满，不得重装。
    npc.heading_rad = locked
    place_geometry(npc, 0, 0, locked, body_clear())
    room:step_npc_ai()
    assert.is_false(npc.ai_self_turn_active)
    assert.is_false(npc.ai_self_turn_armed)
    assert.are.equal(COOLDOWN_TICKS - 1, npc.ai_self_turn_cooldown_ticks)
    -- 冷却期间再次接触：防抖不重触发，锁存朝向不被重复累减。
    place_geometry(npc, 0, 0, locked, body_contact_at(0.9, 0))
    npc.target_heading_rad = locked
    room:step_npc_ai()
    assert.is_false(npc.ai_self_turn_active)
    assert.is_false(npc.ai_self_turn_armed)
    assert.are.equal(COOLDOWN_TICKS - 2, npc.ai_self_turn_cooldown_ticks)
    assert.is_near(locked, npc.target_heading_rad, 1e-9)
    for expected = COOLDOWN_TICKS - 3, 0, -1 do
      npc.target_heading_rad = locked
      place_geometry(npc, 0, 0, locked, body_contact_at(0.9, 0))
      room:step_npc_ai()
      assert.are.equal(expected, npc.ai_self_turn_cooldown_ticks)
      assert.is_false(npc.ai_self_turn_active)
      assert.is_false(npc.ai_self_turn_armed)
    end
    -- 满冷却但接触仍在：仍不重装；脱离接触后重装，再接触才触发第二次右转。
    place_geometry(npc, 0, 0, locked, body_clear())
    room:step_npc_ai()
    assert.is_true(npc.ai_self_turn_armed)
    assert.is_false(npc.ai_self_turn_active)
    place_geometry(npc, 0, 0, locked, body_contact_at(0.9, 0))
    room:step_npc_ai()
    assert.is_true(npc.ai_self_turn_active)
    assert.is_false(npc.ai_self_turn_armed)
    assert.is_near(H.normalize_angle(locked - math.pi / 2), npc.ai_self_turn_target_rad, 1e-9)
  end)

  it("回场区内脱离接触且满冷却后仍允许重装，回到场内第一拍接触即触发右转且回场转向始终优先", function()
    local room, _, _, npc = new_room_with_npc()
    local heading = 0.5
    place_geometry(npc, 0, 0, heading, body_contact_at(0.9, 0))
    room:step_npc_ai()
    assert.is_true(npc.ai_self_turn_active and not npc.ai_self_turn_armed)
    assert.are.equal(COOLDOWN_TICKS, npc.ai_self_turn_cooldown_ticks)

    -- 在回场区内逐拍冷却：回场方向优先，脱离接触且冷却归零后应重装而非被 not near_boundary 阻止。
    local bx = HALF_W - 4
    for i = 1, COOLDOWN_TICKS do
      place_geometry(npc, bx, 0, heading, body_clear())
      room:step_npc_ai()
      assert.are.equal(COOLDOWN_TICKS - i, npc.ai_self_turn_cooldown_ticks)
      assert.is_false(npc.ai_self_turn_active)
      assert.is_near(math.pi, npc.target_heading_rad, 1e-9)
    end
    assert.is_true(npc.ai_self_turn_armed)
    assert.are.equal(0, npc.ai_self_turn_cooldown_ticks)

    -- 回到入场内第一拍再次接触蛇身：双门控已满足，应恢复触发右转。
    place_geometry(npc, 0, 0, heading, body_contact_at(0.9, 0))
    room:step_npc_ai()
    assert.is_true(npc.ai_self_turn_active)
    assert.is_false(npc.ai_self_turn_armed)
    assert.are.equal(COOLDOWN_TICKS, npc.ai_self_turn_cooldown_ticks)
    assert.is_near(H.normalize_angle(heading - math.pi / 2), npc.ai_self_turn_target_rad, 1e-9)
  end)

  it("释放蛇槽位复位 NPC 运行时完整清理右转与冷却标量状态，新占用槽位恢复初始状态", function()
    local room, state, slot, npc = new_room_with_npc()
    place_geometry(npc, 0, 0, 0, body_contact_at(0.9, 0))
    room:step_npc_ai()
    assert.is_true(npc.ai_self_turn_active and npc.ai_self_turn_cooldown_ticks == COOLDOWN_TICKS)
    assert.is_true(state:release_snake_at(slot))
    assert.is_false(npc.in_use)
    assert.is_false(npc.ai_self_turn_active)
    assert.is_true(npc.ai_self_turn_armed)
    assert.are.equal(0, npc.ai_self_turn_target_rad)
    assert.are.equal(0, npc.ai_self_turn_cooldown_ticks)
    assert.are.equal(0, npc.ai_target_id)
    assert.are.equal(0, npc.ai_next_decision_tick)
    local fresh = assert(state:allocate_npc_snake())
    assert.is_false(fresh.ai_self_turn_active)
    assert.is_true(fresh.ai_self_turn_armed)
    assert.are.equal(0, fresh.ai_self_turn_target_rad)
    assert.are.equal(0, fresh.ai_self_turn_cooldown_ticks)
  end)
end)
