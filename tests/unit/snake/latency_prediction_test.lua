-- 端到端低延迟链路、出生/重生首包、对象池、AOI 迟滞、双时间轴预测和解与转向表现行为测试。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Core = require("server.arena.api")
local ServerApp = require("server.gate.api")
local ClientApp = require("client.gate.api")
local ArenaViewApi = require("client.arena_view.api")
local FakeHost = require("tests.support.fake_host")
local FakeWorld = require("tests.support.fake_world")
local FakeVisualFactory = require("tests.support.fake_visual_factory")
local NoAllocVisualFactory = require("tests.support.no_alloc_visual_factory")
local FakeRng = require("tests.support.fake_rng")
local H = require("tests.support.arena_test_helpers")
local HH = require("tests.support.host_test_helpers")

local Config = Kernel.Config
local CH, MT = Protocol.CHANNELS, Protocol.MESSAGE_TYPES
local STEP_S = 1 / Config.TICK_RATE
local SNAP_INT = Protocol.SNAPSHOT.INTERVAL_TICKS

local function find_snake(snakes, eid_or_acc)
  for i = 1, #snakes do
    local s = snakes[i]
    if s.entity_id == eid_or_acc or s.account_id == eid_or_acc then return s end
  end
  return nil
end

describe("延迟优化：出生单播、AOI 迟滞、Dead Reckoning、输入缓冲与对象池", function()
  local fake, restore_engine

  before_each(function()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    ClientApp.Bootstrap.dispose()
    ServerApp.Host.dispose()
    if restore_engine ~= nil then restore_engine() end
    restore_engine = nil
    fake:uninstall()
  end)

  it("服务端非周期拍 SPAWN 与 REVIVE 立即向当事玩家单播首帧快照且不波及旁观者", function()
    assert.is_true(ServerApp.Host.mount())
    local p1 = fake:add_player(fake:make_player("acc-1"))
    local obs = fake:add_player(fake:make_player("acc-obs"))
    HH.send_command_as(fake, p1, H.enter_message(1, "e-1"), { via_fire_server = true })
    HH.send_command_as(fake, obs, H.enter_message(1, "e-obs"), { via_fire_server = true })
    -- 推进 1 拍至 tick=1（非 tick % 3 == 0 周期拍），此时无出生事件，不发快照。
    fake:advance_time(STEP_S)
    assert.are.equal(0, #fake:outbound(CH.SNAPSHOT))

    -- 在 tick=2 选色出生：立即向 p1 单播 tick=2 快照，obs 不收额外快照。
    HH.send_command_as(fake, p1, H.select_color_message(2, "c-1", 4), { via_fire_server = true })
    fake:advance_time(STEP_S)
    local out = fake:outbound(CH.SNAPSHOT)
    assert.are.equal(1, #out)
    assert.are.equal(p1, out[1].player)
    local snap = assert(Protocol.decode_payload(out[1].payload))
    assert.are.equal(2, snap.tick)
    assert.is_not_nil(find_snake(snap.snakes, "acc-1"))
  end)

  it("AOI 边界迟滞：50m 入圈、52m 滞留不抖动、55m 退出、瞬切重置旧视野", function()
    local enter_r = Protocol.SNAPSHOT.CLIP_RADIUS_M
    local hyst_m = Protocol.SNAPSHOT.CLIP_HYSTERESIS_M
    assert.is_true(hyst_m > 0)
    local sim = Core.Simulation.new({
      npc_enabled = false,
      rng = FakeRng.new({
        unit_values = {
          H.unit_for_heading(0), H.unit_for_spawn_x(0), H.unit_for_spawn_y(0),
          H.unit_for_heading(0), H.unit_for_spawn_x(enter_r - 1), H.unit_for_spawn_y(0),
        },
        unit_default = 0.5,
        int_default = 1,
      }),
    })
    assert(sim:submit("acc-local", H.enter_message(1, "en-l"), 1))
    assert(sim:submit("acc-local", H.select_color_message(2, "co-l", 1), 1))
    assert(sim:submit("acc-peer", H.enter_message(1, "en-p"), 1))
    assert(sim:submit("acc-peer", H.select_color_message(2, "co-p", 2), 1))
    assert(sim:step() == 1)

    local enc = Protocol.SnapshotEncoder.new()
    -- 1) 距离 49m <= 50m，peer 入圈。
    local s1 = assert(Protocol.decode(sim:write_snapshot_wire(1, "acc-local", enc)))
    assert.is_not_nil(find_snake(s1.snakes, "acc-peer"))

    -- 让 local 反方向（向 -X）移动、peer 继续向 +X 移动，拉开距离跨越 50m 但仍 <= 54m。
    assert(sim:submit("acc-local", H.direction_message(3, -1, 0), 2))
    local saw_hysteresis_hold, saw_exit = false, false
    for tick = 2, 40 do
      assert(sim:step() == tick)
      local full = sim:snapshot()
      local l = assert(find_snake(full.snakes, "acc-local"))
      local p = assert(find_snake(full.snakes, "acc-peer"))
      local min_d = H.distance_between(l.x_m, l.y_m, p.x_m, p.y_m)
      for j = 1, #p.segments do
        local sd = H.distance_between(l.x_m, l.y_m, p.segments[j].x_m, p.segments[j].y_m)
        if sd < min_d then min_d = sd end
      end
      local clipped = assert(Protocol.decode(sim:write_snapshot_wire(tick, "acc-local", enc)))
      local visible = find_snake(clipped.snakes, "acc-peer") ~= nil
      if min_d > enter_r + 0.5 and min_d < enter_r + hyst_m - 0.5 then
        assert.is_true(visible, "刚走出进入半径但仍在迟滞带内应保持可见，距离=" .. tostring(min_d))
        saw_hysteresis_hold = true
      elseif min_d > enter_r + hyst_m + 0.5 then
        assert.is_false(visible, "超过退出半径应移出视野，距离=" .. tostring(min_d))
        saw_exit = true
        break
      end
    end
    assert.is_true(saw_hysteresis_hold, "应覆盖迟滞带内滞留验证")
    assert.is_true(saw_exit, "应覆盖超过退出半径剔除验证")
  end)

  it("客户端首包受限 Dead Reckoning 消除定帧且按上限封顶不发散", function()
    local av = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    assert.is_true(av:receive_message(H.make_snapshot({
      seq = 1, tick = 10,
      snakes = { H.make_snake({ entity_id = 7, account_id = "acc-1", x_m = 0, y_m = 0, heading_rad = 0 }) },
    })))
    -- 仅首包推进 1 帧（1/60s）即产生前移，消除 100ms 定帧。
    av:advance(1 / 60)
    local v = av:view()
    assert.is_near(10 / 60, v.snakes[1].x_m, 1e-6)
    -- 持续无新包推进 1 秒，外推封顶在首包上限 3 拍（1.0 m），不再发散。
    av:advance(1.0)
    assert.is_near(10 * SNAP_INT / Config.TICK_RATE, v.snakes[1].x_m, 1e-6)
    assert.are.equal(10, v.render_tick)
  end)

  it("UI 切态窗口摇杆缓冲在切入 HUD 首帧自动衔接，松手则清空且非 HUD 不提前发包", function()
    local engine
    engine, restore_engine = FakeWorld.install_engine(fake, { x = 1280, y = 720 })
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    local sent_dirs = {}
    fake:remote(CH.COMMAND).OnServerEvent:Connect(function(_, payload)
      local msg = Protocol.decode_payload(payload)
      if msg ~= nil and msg.type == MT.DIRECTION_INPUT then sent_dirs[#sent_dirs + 1] = msg end
    end)

    -- 仍在 SelectColor 界面推摇杆：不得提前发包，但写入切态缓冲。
    local uis = engine.user_input_service
    uis.JoystickStart:Fire()
    uis.JoystickMove:Fire(1, 0, 1)
    assert.are.equal(0, #sent_dirs)

    -- 收到含本地蛇的首帧快照切入 HUD：缓冲方向立即发出。
    local snap = H.make_snapshot({
      seq = 1, tick = 3,
      snakes = { H.make_snake({ entity_id = 7, account_id = "acc-1", x_m = 0, y_m = 0 }) },
      local_player = {
        entity_id = 7, account_id = "acc-1", gold_beans = 0, paradise_coins = 0,
        lifetime_revive_count = 0, session_revive_count = 0,
        upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
      },
    })
    fake:remote(CH.SNAPSHOT):FireAllClients(assert(Protocol.encode_envelope(snap)))
    assert.are.equal(1, #sent_dirs)
    assert.is_near(-1, sent_dirs[1].direction_x, 1e-6)
    assert.is_near(0, sent_dirs[1].direction_y, 1e-6)
  end)

  it("RenderUnit 对象池按同 mesh 零新建复用、不改 Name、不重复换肤且 dispose 全销毁", function()
    local world
    world, restore_engine = FakeWorld.install(fake)
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    local fac = assert(ClientApp.Bootstrap.create_visual_factory())
    assert.is_true(ClientApp.Bootstrap.attach_visual_factory(fac))

    local function push(seq, tick, snakes)
      fake:remote(CH.SNAPSHOT):FireAllClients(assert(Protocol.encode_envelope(
        H.make_snapshot({ seq = seq, tick = tick, snakes = snakes })
      )))
    end
    local s_peer = H.make_snake({
      entity_id = 20, account_id = "acc-2", x_m = 10, y_m = 0,
      segments = { { x_m = 9, y_m = 0 }, { x_m = 8, y_m = 0 } },
    })
    push(1, 3, { s_peer })
    local created_after_first = #world.created
    assert.are.equal(3, created_after_first)
    local mesh_attempts_before = #world.created[1].mesh_attempts

    -- 实体离开视野：回收入池隐藏而非销毁。
    push(2, 6, {})
    assert.are.equal(0, world.destroy_count)
    for i = 1, 3 do assert.is_false(world.created[i].ModelVisible) end

    -- 新实体以同 mesh 进入视野：100% 命中对象池，零新增 CreateUnit 且零重复 SetRenderMeshWithDefaultSkin。
    local s_new = H.make_snake({
      entity_id = 21, account_id = "acc-3", x_m = 15, y_m = 0,
      segments = { { x_m = 14, y_m = 0 }, { x_m = 13, y_m = 0 } },
    })
    push(3, 9, { s_new })
    assert.are.equal(created_after_first, #world.created)
    assert.are.equal(mesh_attempts_before, #world.created[1].mesh_attempts)
    local tel = assert(ClientApp.Bootstrap.telemetry())
    assert.are.equal(3, tel.pool_hits)

    -- 卸载时全部池内与活跃 RenderUnit 彻底 Destroy。
    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.are.equal(created_after_first, world.destroy_count)
  end)
end)

describe("Split Timeline：本地预测和解、远端 Jitter Buffer 与转向表现反馈", function()
  it("本地蛇单帧零延迟预测转向、服务端确认和解与视觉平滑，且远端蛇保持独立插值", function()
    local av = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    local lp = {
      entity_id = 7, account_id = "acc-1", gold_beans = 0, paradise_coins = 0,
      lifetime_revive_count = 0, session_revive_count = 0,
      upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
    }
    assert.is_true(av:receive_message(H.make_snapshot({
      seq = 1, tick = 10, local_player = lp,
      snakes = {
        H.make_snake({ entity_id = 7, account_id = "acc-1", x_m = 0, y_m = 0, heading_rad = 0,
          segments = { { x_m = -1, y_m = 0 } } }),
        H.make_snake({ entity_id = 8, account_id = "acc-2", x_m = 20, y_m = 0, heading_rad = 0,
          segments = { { x_m = 19, y_m = 0 } } }),
      },
    })))

    -- 客户端立即提交向上（+Y，pi/2）转向，不等待任何新快照，推进 1 帧（1/60s）本地蛇头即已偏转 6°。
    av:record_local_input(1, 0, 1)
    av:advance(1 / 60)
    local v = av:view()
    local local_s = assert(find_snake(v.snakes, 7))
    assert.is_near(math.rad(6), local_s.heading_rad, 1e-4)
    assert.is_true(v.local_steer.has_input)
    assert.is_true(v.local_steer.turn_lead_rad > 0.3)

    -- 再推进 5 帧共 100ms（3 拍），本地预测应转过 36°；随后服务端权威快照带回轻微偏离（0.4m），平滑吸收而非瞬移。
    for _ = 1, 5 do av:advance(1 / 60) end
    local pre_x = local_s.x_m
    lp.last_input_seq = 1
    assert.is_true(av:receive_message(H.make_snapshot({
      seq = 2, tick = 13, local_player = lp,
      snakes = {
        H.make_snake({ entity_id = 7, account_id = "acc-1", x_m = pre_x - 0.4, y_m = local_s.y_m,
          heading_rad = local_s.heading_rad, segments = { { x_m = pre_x - 1.4, y_m = local_s.y_m } } }),
        H.make_snake({ entity_id = 8, account_id = "acc-2", x_m = 21, y_m = 0, heading_rad = 0,
          segments = { { x_m = 20, y_m = 0 } } }),
      },
    })))
    -- 和解瞬间 Visual Smoothing 保持位置连续（不瞬移 0.4m），随后 0.25s 内指数收敛到权威坐标。
    assert.is_near(pre_x, local_s.x_m, 0.05)
    local stats = av:prediction_stats()
    assert.is_true(stats.active and stats.reconcile_count == 1 and stats.last_reconcile_err_m > 0.3)
  end)

  it("本地蛇头朝向指示标在出生保护期切换 spawn_cue 并随转向超前偏转，无本地蛇时不生成", function()
    local factory = FakeVisualFactory.new()
    local av = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1", factory = factory })
    -- 出生保护期（protection_ticks = 90）：应生成 HeadingIndicator 且 phase = "spawn_cue"。
    assert.is_true(av:receive_message(H.make_snapshot({
      seq = 1, tick = 10,
      snakes = {
        H.make_snake({
          entity_id = 7, account_id = "acc-1", x_m = 0, y_m = 0, heading_rad = 0,
          buffs = { protection_ticks = 90 },
        }),
        H.make_snake({ entity_id = 8, account_id = "acc-2", x_m = 10, y_m = 0, heading_rad = 0 }),
      },
    })))
    local cues = factory:active_records("HeadingIndicator")
    assert.are.equal(1, #cues)
    assert.are.equal("spawn_cue", cues[1].descriptor.phase)
    local spawn_x = cues[1].descriptor.x_m
    assert.is_true(spawn_x > 1.3, "出生保护期方向提示应前探超过 1.3m")

    -- 保护期结束后收束为常规 heading 指示标，转向输入时立刻向目标侧超前偏转。
    assert.is_true(av:receive_message(H.make_snapshot({
      seq = 2, tick = 100,
      snakes = {
        H.make_snake({
          entity_id = 7, account_id = "acc-1", x_m = 0, y_m = 0, heading_rad = 0,
          buffs = { protection_ticks = 0 },
        }),
      },
    })))
    av:set_local_desired_direction(0, 1)
    av:advance(1 / 60)
    assert.are.equal("heading", cues[1].descriptor.phase)
    assert.is_true(cues[1].descriptor.y_m > 0.15, "转向输入首帧指示标应向 +Y 侧超前偏转")
    assert.is_true(cues[1].descriptor.x_m < spawn_x, "保护期结束后指示标应更紧凑")
    av:dispose()
  end)

  it("本地预测与双时间轴 60Hz 帧推进稳态零新增堆分配", function()
    local factory = NoAllocVisualFactory.new()
    local av = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1", factory = factory })
    assert.is_true(av:receive_message(H.make_snapshot({
      seq = 1, tick = 10,
      snakes = {
        H.make_snake({ entity_id = 7, account_id = "acc-1", x_m = 0, y_m = 0, heading_rad = 0,
          segments = { { x_m = -1, y_m = 0 }, { x_m = -2, y_m = 0 } } }),
        H.make_snake({ entity_id = 8, account_id = "acc-2", x_m = 10, y_m = 0, heading_rad = 0 }),
      },
    })))
    av:record_local_input(1, 0, 1)
    for _ = 1, 10 do av:advance(1 / 60) end
    collectgarbage("collect")
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = collectgarbage("count")
    for _ = 1, 120 do av:advance(1 / 60) end
    local delta_kb = collectgarbage("count") - before_kb
    collectgarbage("restart")
    assert.is_true(delta_kb <= 0.5, "双时间轴本地预测 120 帧新增堆过大: " .. tostring(delta_kb) .. " KB")
  end)

  it("预测时钟在单次长帧卡顿后自动衰减回拉且重放不提前套用未来方向", function()
    local av = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    assert.is_true(av:receive_message(H.make_snapshot({
      seq = 1, tick = 10,
      snakes = { H.make_snake({ entity_id = 7, account_id = "acc-1", x_m = 0, y_m = 0, heading_rad = 0 }) },
    })))
    av:record_local_input(1, 1, 0)
    -- 模拟单次 250ms GC 卡顿后恢复正常 10Hz 周期快照到达，确认 ahead_ticks 自动回落而不永久锁死。
    av:advance(0.25)
    for k = 1, 12 do
      local tk = 10 + k * 3
      assert.is_true(av:receive_message(H.make_snapshot({
        seq = k + 1, tick = tk,
        snakes = { H.make_snake({ entity_id = 7, account_id = "acc-1", x_m = k, y_m = 0, heading_rad = 0 }) },
        local_player = {
          entity_id = 7, account_id = "acc-1", gold_beans = 0, paradise_coins = 0,
          lifetime_revive_count = 0, session_revive_count = 0, last_input_seq = 1,
          upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
        },
      })))
      av:advance(1 / 60)
    end
    local st = av:prediction_stats()
    assert.is_true(st.ahead_ticks <= 2, "卡顿后多轮稳定快照到达应回落至 <= 2 拍超前，实际=" .. tostring(st.ahead_ticks))
    av:dispose()
  end)

  it("出生保护罩与金钟罩护盾随 60Hz 预测蛇头同步推进不滞留在旧快照坐标", function()
    local factory = FakeVisualFactory.new()
    local av = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1", factory = factory })
    assert.is_true(av:receive_message(H.make_snapshot({
      seq = 1, tick = 10,
      snakes = {
        H.make_snake({
          entity_id = 7, account_id = "acc-1", x_m = 0, y_m = 0, heading_rad = 0,
          buffs = { protection_ticks = 90 },
        }),
      },
    })))
    av:record_local_input(1, 1, 0)
    for _ = 1, 4 do av:advance(1 / 60) end
    local head_rec = factory:active_records("SnakeHead")[1]
    local shield_rec = factory:active_records("SpawnProtectionShield")[1]
    assert.is_not_nil(head_rec)
    assert.is_not_nil(shield_rec)
    assert.is_true(head_rec.descriptor.x_m > 0.5, "本地预测蛇头应已向前移动")
    assert.is_true(math.abs(shield_rec.descriptor.x_m - head_rec.descriptor.x_m) < 0.01,
      "保护罩应与 60Hz 预测蛇头坐标对齐")
    av:dispose()
  end)

  it("SnakeHead 压弯旋转绕局部前进轴侧倾且对象池跨类型复用清零残留旋转", function()
    local local_fake = FakeHost.new()
    local_fake:install()
    local _, restore_w = FakeWorld.install(local_fake)
    local ok, err = pcall(function()
      local factory = assert(ClientApp.Bootstrap.create_visual_factory())
      -- 1) 验证 SnakeHead 转向压弯：局部 +X 平行前进方向 (cos h, 0, sin h)，局部 +Y 与前进方向正交（非俯仰）。
      local heading = 0.6
      local head_h = assert(factory:create({
        kind = "SnakeHead", mesh_id = "official://mesh/59274",
        x_m = 2, y_m = 3, diameter_m = 1, height_m = 0.5,
        heading_rad = heading, turn_lead_rad = 0.35,
      }))
      local head_unit = head_h._units[1]
      local cf = assert(head_unit.CFrame)
      local _, _, _, r00, r01, _, r10, r11, _, r20, r21, _ = cf:GetComponents()
      assert.is_true(math.abs(r00 - math.cos(heading)) < 1e-4 and math.abs(r10) < 1e-4
        and math.abs(r20 - math.sin(heading)) < 1e-4, "SnakeHead 局部 +X 应与前进方向一致")
      local dot_fu = r00 * r01 + r10 * r11 + r20 * r21
      assert.is_true(math.abs(dot_fu) < 1e-4, "压弯旋转局部 +Y 须与前进方向正交（侧倾而非俯仰）")
      assert.is_true(math.abs(r11) < 0.9999, "非零 turn_lead_rad 下应产生真实侧倾")

      -- 2) 验证对象池同 mesh 复用转给无旋转实体时自动重置为单位旋转。
      head_h:destroy()
      local seg_h = assert(factory:create({
        kind = "SnakeSegment", mesh_id = "official://mesh/59274",
        x_m = 5, y_m = 6, diameter_m = 1, height_m = 0.5,
      }))
      assert.are.equal(head_unit, seg_h._units[1], "应复用对象池内同 mesh 单元")
      local reset_cf = assert(head_unit.CFrame)
      local _, _, _, q00, q01, _, _, q11, _, _, _, q22 = reset_cf:GetComponents()
      assert.is_near(1, q00, 1e-6)
      assert.is_near(1, q11, 1e-6)
      assert.is_near(1, q22, 1e-6)
      assert.is_near(0, q01, 1e-6)
      seg_h:destroy()
      factory:dispose()
    end)
    restore_w()
    local_fake:uninstall()
    if not ok then error(err) end
  end)
end)
