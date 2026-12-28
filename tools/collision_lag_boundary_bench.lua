-- 预测开启后对蛇身碰撞体感（Lag Compensation 边界）的确定性量化验证脚本。
-- 使用零 NPC 确定性 Core.Simulation + 真实 ArenaViewApi.ArenaView + 可控 RTT/Jitter 网络管道，
-- 对比关闭预测 vs 开启预测在三类典型实战碰撞场景下的视觉-权威时空差与急转避障成功率。
local json = require("dkjson")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Core = require("server.arena.api")
local ArenaViewApi = require("client.arena_view.api")
local FakeRng = require("tests.support.fake_rng")
local H = require("tests.support.arena_test_helpers")

local Config = Kernel.Config
local SERVER_STEP_S, CLIENT_FRAME_S, SIM_STEP_S = 1 / Config.TICK_RATE, 1 / 60, 1 / 120
local SNAP_INT = Protocol.SNAPSHOT.INTERVAL_TICKS
local PROT_TICKS = Config.SPAWN.PROTECTION_S * Config.TICK_RATE

local function dist(ax, ay, bx, by)
  local dx, dy = ax - bx, ay - by
  return math.sqrt(dx * dx + dy * dy)
end

local function find_snake(snakes, acc)
  for i = 1, #snakes do
    if snakes[i].account_id == acc then return snakes[i] end
  end
  return nil
end

local function min_body_dist(hx, hy, target)
  local best = dist(hx, hy, target.x_m, target.y_m)
  local segs = target.segments or {}
  for i = 1, #segs do
    local d = dist(hx, hy, segs[i].x_m, segs[i].y_m)
    if d < best then best = d end
  end
  return best
end

-- 构造确定性双蛇交汇仿真：保护期刚结束时双蛇按指定几何进入交汇区。
local function run_case(opts)
  local one_way_s = (opts.rtt_ms or 0) / 2000
  local jitter_s = (opts.jitter_ms or 0) / 2000
  local speed_level = opts.speed_level or 0
  local use_prediction = opts.use_prediction == true
  local scenario = opts.scenario -- 场景类型：中段蛇身撞击、迎面对撞或急转避障
  local speed_mps = 10 + speed_level
  local protect_travel = speed_mps * (PROT_TICKS / Config.TICK_RATE)

  -- 按场景反推安全区内出生点，使保护期结束瞬间（t=3.0s）两蛇进入精确相对几何位置：
  -- 1) head_on：acc-1 在 (-12, 0) 朝 +X，acc-2 在 (+12, 0) 朝 -X 迎面相向；
  -- 2) body_mid / evasion：acc-2 沿 y=0 向 +X 水平横穿（蛇尾拖在 [-14, 0]），acc-1 从 (0, -14) 向 +Y 垂直冲向蛇身中段。
  local p1_h, p1_x, p1_y, p2_h, p2_x, p2_y
  if scenario == "head_on" then
    p1_h, p1_x, p1_y = 0, math.max(-85, -12 - protect_travel), 0
    p2_h, p2_x, p2_y = math.pi, math.min(85, 12 + protect_travel), 0
  else
    -- 让 acc-1 和 acc-2 先在保护期各自向目标起步位匀速接近，保护期结束时精确进入交叉几何。
    p1_h, p1_x, p1_y = math.pi / 2, 0, math.max(-85, -12 - protect_travel)
    p2_h, p2_x, p2_y = 0, math.max(-85, 6 - protect_travel), 0
  end

  local sim = Core.Simulation.new({
    seed = 20261228,
    npc_enabled = false,
    rng = FakeRng.new({
      unit_values = {
        H.unit_for_heading(p1_h), H.unit_for_spawn_x(p1_x), H.unit_for_spawn_y(p1_y),
        H.unit_for_heading(p2_h), H.unit_for_spawn_x(p2_x), H.unit_for_spawn_y(p2_y),
      },
      unit_default = 0.5,
      int_default = 1,
    }),
  })
  assert(sim:set_account_context("acc-1", { permanent_levels = { SNAKE_BODY = 4, SPEED = speed_level } }))
  assert(sim:set_account_context("acc-2", { permanent_levels = { SNAKE_BODY = 18, SPEED = speed_level } }))
  assert(sim:submit("acc-1", H.enter_message(1, "e1"), 1))
  assert(sim:submit("acc-1", H.select_color_message(2, "c1", 3), 1))
  assert(sim:submit("acc-2", H.enter_message(1, "e2"), 1))
  assert(sim:submit("acc-2", H.select_color_message(2, "c2", 7), 1))

  local av = assert(ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" }))
  local encoder = Protocol.SnapshotEncoder.new()
  local snap_seq, cmd_seq = 0, 2
  local sim_time_s, net_queue, pkt_order = 0, {}, 0

  local function net_delay()
    pkt_order = pkt_order + 1
    if jitter_s <= 0 then return one_way_s end
    return math.max(0, one_way_s + math.sin(pkt_order * 1.7320508) * jitter_s)
  end
  local function enqueue(at_s, fn)
    if at_s <= sim_time_s then
      fn()
      return
    end
    net_queue[#net_queue + 1] = { at = at_s, order = pkt_order, fn = fn }
  end
  local function flush_net()
    if #net_queue == 0 then return end
    table.sort(net_queue, function(a, b)
      if a.at == b.at then return a.order < b.order end
      return a.at < b.at
    end)
    while #net_queue > 0 and net_queue[1].at <= sim_time_s + 1e-9 do
      table.remove(net_queue, 1).fn()
    end
  end

  local function send_local_dir(dx, dy)
    cmd_seq = cmd_seq + 1
    local msg = H.direction_message(cmd_seq, dx, dy)
    if use_prediction then
      av:record_local_input(cmd_seq, dx, dy)
    end
    enqueue(sim_time_s + net_delay(), function()
      sim:submit("acc-1", msg)
    end)
  end

  local death_record = nil
  local evaded_triggered = false
  local min_srv_clearance_m = math.huge
  local srv_acc, cli_acc = 0, 0
  local hit_r = Config.SNAKE.BASE_DIAMETER_M

  -- 先推进至 tick=1 完成出生，再在客户端持续输入沿初始方向推进（以在 pred=true 下保持本地预测活跃）。
  while sim_time_s < 6.5 and death_record == nil do
    sim_time_s = sim_time_s + SIM_STEP_S
    flush_net()
    srv_acc = srv_acc + SIM_STEP_S
    while srv_acc + 1e-9 >= SERVER_STEP_S do
      srv_acc = srv_acc - SERVER_STEP_S
      local tick = sim:step()
      local events = sim:drain_events()
      local auth = sim:snapshot()
      local s1, s2 = find_snake(auth.snakes, "acc-1"), find_snake(auth.snakes, "acc-2")
      if s1 ~= nil and s2 ~= nil and tick > PROT_TICKS + 1 then
        local d = min_body_dist(s1.x_m, s1.y_m, s2)
        if d < min_srv_clearance_m then min_srv_clearance_m = d end
      end
      for i = 1, #events do
        local ev = events[i]
        if ev.event_type == Protocol.EVENT_TYPES.DEATH and ev.entity_id == 1 and death_record == nil then
          local view = av:view()
          local vis1, vis2 = find_snake(view.snakes, "acc-1"), find_snake(view.snakes, "acc-2")
          local vdist = nil
          if vis1 ~= nil and vis2 ~= nil then
            vdist = scenario == "head_on" and dist(vis1.x_m, vis1.y_m, vis2.x_m, vis2.y_m)
              or min_body_dist(vis1.x_m, vis1.y_m, vis2)
          end
          local ps_now = av:prediction_stats()
          death_record = {
            tick = tick,
            cause = ev.cause,
            vis_dist_m = vdist,
            ghost_gap_m = vdist ~= nil and (vdist - hit_r) or nil,
            head_offset_m = vis1 ~= nil and dist(vis1.x_m, vis1.y_m, ev.x_m, ev.y_m) or nil,
            pred_active = ps_now.active,
          }
        end
      end
      if tick == 1 or tick % SNAP_INT == 0 then
        snap_seq = snap_seq + 1
        local wire = sim:write_snapshot_wire(snap_seq, "acc-1", encoder)
        local msg = assert(Protocol.decode(wire))
        enqueue(sim_time_s + net_delay(), function()
          av:receive_message(msg)
        end)
      end
    end

    cli_acc = cli_acc + SIM_STEP_S
    while cli_acc + 1e-9 >= CLIENT_FRAME_S do
      cli_acc = cli_acc - CLIENT_FRAME_S
      av:advance(CLIENT_FRAME_S)
      local view = av:view()
      local vis1, vis2 = find_snake(view.snakes, "acc-1"), find_snake(view.snakes, "acc-2")
      if vis1 ~= nil then
        if cmd_seq == 2 then
          -- 激活本地预测并保持初始航向。
          send_local_dir(math.cos(p1_h), math.sin(p1_h))
        elseif scenario == "evasion" and not evaded_triggered and vis2 ~= nil and view.latest_tick > PROT_TICKS then
          -- 当玩家眼睛看到蛇头距离前方敌方蛇身仅剩 3.2m 时紧急右转（+X）避障。
          if min_body_dist(vis1.x_m, vis1.y_m, vis2) <= 3.2 then
            evaded_triggered = true
            send_local_dir(1, 0)
          end
        end
      end
    end
  end

  local ps = av:prediction_stats()
  return {
    scenario = scenario,
    speed_mps = speed_mps,
    rtt_ms = opts.rtt_ms,
    pred = use_prediction,
    pred_active = death_record ~= nil and death_record.pred_active or ps.active,
    reconcile_cnt = ps.reconcile_count,
    max_reconcile_err_m = ps.max_reconcile_err_m,
    collided = death_record ~= nil,
    cause = death_record and death_record.cause or "survived",
    vis_dist_m = death_record and death_record.vis_dist_m or min_srv_clearance_m,
    ghost_gap_m = death_record and death_record.ghost_gap_m or 0,
    head_offset_m = death_record and death_record.head_offset_m or 0,
  }
end

local results = {}
for _, scenario in ipairs({ "body_mid", "head_on", "evasion" }) do
  for _, speed_lv in ipairs({ 0, 15 }) do
    for _, net in ipairs({ { 0, 0 }, { 50, 15 }, { 100, 20 } }) do
      for _, pred in ipairs({ false, true }) do
        results[#results + 1] = run_case({
          scenario = scenario,
          speed_level = speed_lv,
          rtt_ms = net[1],
          jitter_ms = net[2],
          use_prediction = pred,
        })
      end
    end
  end
end

print("=== Collision Lag Compensation Boundary Benchmark ===")
print(string.format("%-9s %-6s %-5s %-5s %-6s %-4s %-12s %-9s %-10s %-9s %-8s",
  "scenario", "speed", "rtt", "pred", "pAct", "rec", "outcome", "vis_dist", "ghost_gap", "head_off", "maxRecE"))
for _, r in ipairs(results) do
  print(string.format("%-9s %3.0fm/s %3dms %-5s %-6s %4d %-12s %7.2fm  %+7.2fm   %6.2fm  %6.2fm",
    r.scenario, r.speed_mps, r.rtt_ms, tostring(r.pred), tostring(r.pred_active), r.reconcile_cnt,
    r.cause, r.vis_dist_m or -1, r.ghost_gap_m or 0, r.head_offset_m or 0, r.max_reconcile_err_m or 0))
end

if arg[1] == "--out" and arg[2] ~= nil then
  local f = assert(io.open(arg[2], "wb"))
  f:write(json.encode(results, { indent = true }))
  f:write("\n")
  f:close()
  print("\nSaved collision boundary report to " .. arg[2])
end
