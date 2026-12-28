-- 离线确定性双端 Click-to-Photon 分段延迟、出生/重生卡顿与对象池/AOI 边界压测工具。
-- 通过真实 ServerApp.Host + ClientApp.Bootstrap + FakeHost + FakeWorld 采集可复现基线与阶段对照。
local json = require("dkjson")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ServerApp = require("server.gate.api")
local ClientApp = require("client.gate.api")
local FakeHost = require("tests.support.fake_host")
local FakeWorld = require("tests.support.fake_world")
local ArenaHelpers = require("tests.support.arena_test_helpers")

local Config = Kernel.Config
local CH, MT = Protocol.CHANNELS, Protocol.MESSAGE_TYPES
local SERVER_STEP_S = 1 / Config.TICK_RATE
local CLIENT_FRAME_S = 1 / 60
local SIM_STEP_S = 1 / 120
local TWO_PI = math.pi * 2

local function angle_delta_signed(from_rad, to_rad)
  return (to_rad - from_rad + math.pi) % TWO_PI - math.pi
end

local function angle_diff_abs(a, b)
  return math.abs(angle_delta_signed(a, b))
end

local function percentile(sorted, p)
  if #sorted == 0 then return 0 end
  local idx = math.ceil(#sorted * p)
  if idx < 1 then idx = 1 end
  if idx > #sorted then idx = #sorted end
  return sorted[idx]
end

local function summarize(values)
  if #values == 0 then
    return { n = 0, p50 = 0, p95 = 0, min = 0, max = 0, mean = 0 }
  end
  local copy = {}
  local sum = 0
  for i = 1, #values do
    copy[i] = values[i]
    sum = sum + values[i]
  end
  table.sort(copy)
  return {
    n = #copy,
    p50 = percentile(copy, 0.50),
    p95 = percentile(copy, 0.95),
    min = copy[1],
    max = copy[#copy],
    mean = sum / #copy,
  }
end

local function find_local_snake(view)
  if view == nil or view.local_entity_id == nil then return nil end
  local snakes = view.snakes
  for i = 1, #snakes do
    if snakes[i].entity_id == view.local_entity_id then return snakes[i] end
  end
  return nil
end

-- 搭建可配置单向延迟与周期抖动的离线双端仿真夹具。
local function create_harness(opts)
  opts = opts or {}
  local one_way_s = (opts.one_way_ms or 0) / 1000
  local jitter_s = (opts.jitter_ms or 0) / 1000
  local fake = FakeHost.new()
  fake:install()
  local engine, restore_engine = FakeWorld.install_engine(fake, { x = 1280, y = 720 })

  local sim_time_s = 0
  local net_queue = {}
  local packet_seq = 0
  local stats = {
    create_unit_calls = 0,
    create_unit_cpu_ms = 0,
    server_step_cpu_ms = 0,
    server_step_count = 0,
    client_frame_cpu_ms = 0,
    client_frame_count = 0,
    snap_send_count = 0,
    errors = 0,
  }
  local hooks = {
    on_cmd_sent = nil,
    on_cmd_recv_server = nil,
    on_snap_sent_server = nil,
    on_snap_recv_client = nil,
    on_server_heartbeat_done = nil,
  }

  local raw_create = _G.World.CreateUnit
  _G.World.CreateUnit = function(world, unit_type, values)
    local t0 = os.clock()
    local u = raw_create(world, unit_type, values)
    local elapsed_ms = (os.clock() - t0) * 1000
    if unit_type == "RenderUnit" then
      stats.create_unit_calls = stats.create_unit_calls + 1
      stats.create_unit_cpu_ms = stats.create_unit_cpu_ms + elapsed_ms
    end
    return u
  end

  local function compute_delay_s()
    packet_seq = packet_seq + 1
    if jitter_s <= 0 then return one_way_s end
    local wave = math.sin(packet_seq * 1.7320508)
    return math.max(0, one_way_s + wave * jitter_s)
  end

  local function schedule_packet(deliver_at, fn)
    if deliver_at <= sim_time_s then
      fn()
      return
    end
    net_queue[#net_queue + 1] = { at = deliver_at, order = packet_seq, fn = fn }
  end

  local function flush_network()
    if #net_queue == 0 then return end
    table.sort(net_queue, function(a, b)
      if a.at == b.at then return a.order < b.order end
      return a.at < b.at
    end)
    while #net_queue > 0 and net_queue[1].at <= sim_time_s + 1e-9 do
      local item = table.remove(net_queue, 1)
      item.fn()
    end
  end

  -- 在 Host.mount / Bootstrap.init 前包装 RemoteEvent，捕获双端真实收发时刻。
  local all_channels = { CH.COMMAND, CH.SNAPSHOT, CH.EVENT, CH.REVIVE, CH.SHOP, CH.LEADERBOARD }
  for _, ch in ipairs(all_channels) do
    local remote = fake:remote(ch)
    local orig_fire_server = remote.FireServer
    local orig_fire_client = remote.FireClient
    local orig_fire_all = remote.FireAllClients

    function remote.FireServer(rself, payload)
      local decoded = ch == CH.COMMAND and Protocol.decode_payload(payload) or nil
      if decoded ~= nil and hooks.on_cmd_sent ~= nil then
        hooks.on_cmd_sent(decoded, sim_time_s)
      end
      local delay = compute_delay_s()
      schedule_packet(sim_time_s + delay, function()
        if decoded ~= nil and hooks.on_cmd_recv_server ~= nil then
          hooks.on_cmd_recv_server(decoded, sim_time_s)
        end
        orig_fire_server(rself, payload)
      end)
    end

    function remote.FireClient(rself, player, payload)
      local decoded = ch == CH.SNAPSHOT and Protocol.decode_payload(payload) or nil
      if decoded ~= nil then
        stats.snap_send_count = stats.snap_send_count + 1
        if hooks.on_snap_sent_server ~= nil then hooks.on_snap_sent_server(decoded, sim_time_s) end
      end
      local delay = compute_delay_s()
      schedule_packet(sim_time_s + delay, function()
        if decoded ~= nil and hooks.on_snap_recv_client ~= nil then
          hooks.on_snap_recv_client(decoded, sim_time_s)
        end
        orig_fire_client(rself, player, payload)
      end)
    end

    function remote.FireAllClients(rself, payload)
      local decoded = ch == CH.SNAPSHOT and Protocol.decode_payload(payload) or nil
      if decoded ~= nil then
        stats.snap_send_count = stats.snap_send_count + 1
        if hooks.on_snap_sent_server ~= nil then hooks.on_snap_sent_server(decoded, sim_time_s) end
      end
      local delay = compute_delay_s()
      schedule_packet(sim_time_s + delay, function()
        if decoded ~= nil and hooks.on_snap_recv_client ~= nil then
          hooks.on_snap_recv_client(decoded, sim_time_s)
        end
        orig_fire_all(rself, payload)
      end)
    end
  end

  assert(ServerApp.Host.mount())
  fake:add_player(fake.local_player)
  assert(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))

  local srv_acc, cli_acc = 0, 0
  local function step(duration_s, on_frame)
    local target = sim_time_s + duration_s
    while sim_time_s + 1e-9 < target do
      local dt = math.min(SIM_STEP_S, target - sim_time_s)
      sim_time_s = sim_time_s + dt
      flush_network()
      srv_acc = srv_acc + dt
      while srv_acc + 1e-9 >= SERVER_STEP_S do
        srv_acc = srv_acc - SERVER_STEP_S
        local t0 = os.clock()
        fake:advance_time(SERVER_STEP_S)
        stats.server_step_cpu_ms = stats.server_step_cpu_ms + (os.clock() - t0) * 1000
        stats.server_step_count = stats.server_step_count + 1
        if hooks.on_server_heartbeat_done ~= nil then hooks.on_server_heartbeat_done(sim_time_s) end
        flush_network()
      end
      cli_acc = cli_acc + dt
      while cli_acc + 1e-9 >= CLIENT_FRAME_S do
        cli_acc = cli_acc - CLIENT_FRAME_S
        local t0 = os.clock()
        fake:advance_frame(CLIENT_FRAME_S)
        stats.client_frame_cpu_ms = stats.client_frame_cpu_ms + (os.clock() - t0) * 1000
        stats.client_frame_count = stats.client_frame_count + 1
        flush_network()
        if on_frame ~= nil then on_frame(sim_time_s) end
      end
    end
  end

  local function dispose()
    _G.World.CreateUnit = raw_create
    ClientApp.Bootstrap.dispose()
    ServerApp.Host.dispose()
    if restore_engine ~= nil then restore_engine() end
    fake:uninstall()
  end

  return {
    fake = fake, engine = engine, stats = stats, hooks = hooks,
    now = function() return sim_time_s end,
    step = step, dispose = dispose,
  }
end

-- 场景 A：稳态转向 Click-to-Photon 6 段拆解（采样 -> 发送 -> 上行 -> 服务端排拍 -> 快照节拍 -> 下行 -> 客户端渲染响应）。
local function measure_steady_steering(one_way_ms, jitter_ms, trials, phase_offset_s)
  local h = create_harness({ one_way_ms = one_way_ms, jitter_ms = jitter_ms })
  h.step(0.15)
  assert(ClientApp.Bootstrap.input():select_color(3))
  h.step(0.50)

  local view = ClientApp.Bootstrap.view()
  local local_snake = find_local_snake(view)
  if local_snake == nil then
    h.dispose()
    return nil, "spawn_failed"
  end

  local uis = h.engine.user_input_service
  local records = {}
  local cur_trial = nil

  h.hooks.on_cmd_sent = function(msg, now)
    if cur_trial ~= nil and msg.type == MT.DIRECTION_INPUT and cur_trial.t_send == nil then
      cur_trial.t_send = now
      cur_trial.cmd_seq = msg.seq
    end
  end
  h.hooks.on_cmd_recv_server = function(msg, now)
    if cur_trial ~= nil and msg.type == MT.DIRECTION_INPUT and msg.seq == cur_trial.cmd_seq and cur_trial.t_srv_recv == nil then
      cur_trial.t_srv_recv = now
    end
  end
  h.hooks.on_server_heartbeat_done = function(now)
    if cur_trial ~= nil and cur_trial.t_srv_recv ~= nil and cur_trial.t_srv_step == nil then
      -- 指令到达服务端后，下一个 Heartbeat 推进一拍即完成权威转向结算。
      cur_trial.t_srv_step = now
    end
  end
  h.hooks.on_snap_sent_server = function(msg, now)
    if cur_trial ~= nil and cur_trial.t_srv_recv ~= nil then
      local snakes = msg.snakes or {}
      for i = 1, #snakes do
        if snakes[i].account_id == "acc-1" then
          local delta = angle_delta_signed(cur_trial.start_heading, snakes[i].heading_rad)
          if cur_trial.t_snap_send == nil and delta * cur_trial.turn_sign >= math.rad(5) then
            cur_trial.t_snap_send = now
            cur_trial.snap_tick = msg.tick
          end
          if cur_trial.t_srv_36 == nil and delta * cur_trial.turn_sign >= math.rad(35) then
            cur_trial.t_srv_36 = now
          end
          break
        end
      end
    end
  end
  h.hooks.on_snap_recv_client = function(msg, now)
    if cur_trial ~= nil and cur_trial.snap_tick ~= nil and msg.tick == cur_trial.snap_tick and cur_trial.t_snap_recv == nil then
      cur_trial.t_snap_recv = now
    end
  end

  if phase_offset_s > 0 then h.step(phase_offset_s) end

  for idx = 1, trials do
    -- 等待蛇头完全停止转向（连续多帧直线前进且远离墙壁），杜绝前一次转向残余角速度污染采样。
    local stable_frames = 0
    local prev_h = nil
    local settle_deadline = h.now() + 0.60
    while h.now() < settle_deadline and stable_frames < 8 do
      h.step(CLIENT_FRAME_S)
      local s_chk = find_local_snake(ClientApp.Bootstrap.view())
      if s_chk ~= nil then
        if prev_h ~= nil and angle_diff_abs(prev_h, s_chk.heading_rad) < 1e-4 then
          stable_frames = stable_frames + 1
        else
          stable_frames = 0
        end
        prev_h = s_chk.heading_rad
      end
    end
    -- 在静置后叠加非整数倍节拍的小偏移以打散 30Hz/10Hz/60Hz 采样相位。
    h.step(((idx - 1) % 5) * 0.017)

    local s = find_local_snake(ClientApp.Bootstrap.view())
    if s == nil then break end
    -- 始终向场心偏转的一侧施加 90° 目标方向，避免贴墙触发自动沿墙滑行干扰。
    local left_rad = s.heading_rad + math.pi / 2
    local right_rad = s.heading_rad - math.pi / 2
    local dl = (s.x_m + math.cos(left_rad) * 10) ^ 2 + (s.y_m + math.sin(left_rad) * 10) ^ 2
    local dr = (s.x_m + math.cos(right_rad) * 10) ^ 2 + (s.y_m + math.sin(right_rad) * 10) ^ 2
    local turn_sign = dl <= dr and 1 or -1
    local target_rad = turn_sign > 0 and left_rad or right_rad
    local wx, wy = math.cos(target_rad), math.sin(target_rad)
    local sx, sy = -wx, -wy
    cur_trial = {
      start_heading = s.heading_rad,
      target_rad = target_rad,
      turn_sign = turn_sign,
      t_sample = h.now(),
      t_send = nil,
      t_srv_recv = nil,
      t_srv_step = nil,
      t_snap_send = nil,
      t_snap_recv = nil,
      t_photon = nil,
      t_srv_36 = nil,
      t_cli_36 = nil,
      cmd_seq = nil,
      snap_tick = nil,
    }
    uis.JoystickStart:Fire()
    uis.JoystickMove:Fire(sx, sy, 1)

    local deadline = h.now() + 0.65
    while h.now() < deadline and (cur_trial.t_photon == nil or cur_trial.t_snap_recv == nil or cur_trial.t_cli_36 == nil) do
      h.step(CLIENT_FRAME_S, function(now)
        local cur_s = find_local_snake(ClientApp.Bootstrap.view())
        if cur_s ~= nil then
          local delta = angle_delta_signed(cur_trial.start_heading, cur_s.heading_rad)
          if cur_trial.t_photon == nil and delta * cur_trial.turn_sign >= math.rad(5) then
            cur_trial.t_photon = now
          end
          if cur_trial.t_cli_36 == nil and delta * cur_trial.turn_sign >= math.rad(35) then
            cur_trial.t_cli_36 = now
          end
        end
      end)
    end
    uis.JoystickEnd:Fire()
    h.step(0.15)

    if cur_trial.t_send ~= nil and cur_trial.t_srv_recv ~= nil and cur_trial.t_srv_step ~= nil
      and cur_trial.t_snap_send ~= nil and cur_trial.t_snap_recv ~= nil and cur_trial.t_photon ~= nil
      and cur_trial.t_cli_36 ~= nil
    then
      local sample_to_send = (cur_trial.t_send - cur_trial.t_sample) * 1000
      local uplink = (cur_trial.t_srv_recv - cur_trial.t_send) * 1000
      local srv_queue = math.max(0, (cur_trial.t_srv_step - cur_trial.t_srv_recv) * 1000)
      local snap_cadence = math.max(0, (cur_trial.t_snap_send - cur_trial.t_srv_step) * 1000)
      local downlink = (cur_trial.t_snap_recv - cur_trial.t_snap_send) * 1000
      local snap_to_photon = (cur_trial.t_photon - cur_trial.t_snap_recv) * 1000
      local total_c2p = (cur_trial.t_photon - cur_trial.t_sample) * 1000
      -- 理论 35° 纯物理耗时 = 35/360 = 97.2ms；从 t_sample 到 t_cli_36 减去纯物理耗时即端到端相位延迟。
      local turn35_c2p = (cur_trial.t_cli_36 - cur_trial.t_sample) * 1000
      local phase_lag_ms = turn35_c2p - (35 / Config.MOVEMENT.TURN_RATE_DEG_PER_S) * 1000
      records[#records + 1] = {
        sample_to_send_ms = sample_to_send,
        uplink_ms = uplink,
        srv_queue_tick_ms = srv_queue,
        snap_cadence_ms = snap_cadence,
        downlink_ms = downlink,
        snap_to_photon_ms = snap_to_photon,
        total_c2p_ms = total_c2p,
        phase_lag_ms = phase_lag_ms,
        logic_ms = sample_to_send + srv_queue,
        net_and_interp_ms = total_c2p - (sample_to_send + srv_queue),
      }
    else
      h.stats.errors = h.stats.errors + 1
    end
    cur_trial = nil
    -- 间隔一个非整数倍节拍的时间以打散相位分布。
    h.step(0.141)
  end

  local avg_srv_cpu = h.stats.server_step_count > 0 and (h.stats.server_step_cpu_ms / h.stats.server_step_count) or 0
  local avg_cli_cpu = h.stats.client_frame_count > 0 and (h.stats.client_frame_cpu_ms / h.stats.client_frame_count) or 0
  local errors = h.stats.errors
  h.dispose()
  return {
    records = records,
    errors = errors,
    avg_srv_step_cpu_ms = avg_srv_cpu,
    avg_cli_frame_cpu_ms = avg_cli_cpu,
  }
end

-- 场景 B：出生首帧 Handover + UI 切态窗口输入衔接 + Cold Instantiation Hitch。
local function measure_spawn_handover(one_way_ms, jitter_ms, pre_delay_s)
  local h = create_harness({ one_way_ms = one_way_ms, jitter_ms = jitter_ms })
  h.step(0.12 + pre_delay_s)

  local uis = h.engine.user_input_service
  local creates_before = h.stats.create_unit_calls
  local cpu_before = h.stats.create_unit_cpu_ms
  local t_select = h.now()
  local early_dir_sent_after_hud = false
  local t_first_snap, t_first_move, spawn_creates, spawn_cpu_ms = nil, nil, 0, 0
  local first_x, first_y = nil, nil

  h.hooks.on_cmd_sent = function(msg)
    if msg.type == MT.DIRECTION_INPUT and (msg.direction_x ~= 0 or msg.direction_y ~= 0) then
      early_dir_sent_after_hud = true
    end
  end

  assert(ClientApp.Bootstrap.input():select_color(5))

  -- 选色后 16ms（典型 UI 切态等待窗口内）推摇杆，验证是否被吞。
  h.step(CLIENT_FRAME_S)
  uis.JoystickStart:Fire()
  uis.JoystickMove:Fire(1, 0, 1)

  local deadline = h.now() + 0.60
  while h.now() < deadline and t_first_move == nil do
    h.step(CLIENT_FRAME_S, function(now)
      local s = find_local_snake(ClientApp.Bootstrap.view())
      if s ~= nil then
        if t_first_snap == nil then
          t_first_snap = now
          first_x, first_y = s.x_m, s.y_m
          spawn_creates = h.stats.create_unit_calls - creates_before
          spawn_cpu_ms = h.stats.create_unit_cpu_ms - cpu_before
        else
          local dx, dy = s.x_m - first_x, s.y_m - first_y
          if dx * dx + dy * dy > 1e-4 then
            t_first_move = now
          end
        end
      end
    end)
  end
  uis.JoystickEnd:Fire()

  local tel = ClientApp.Bootstrap.telemetry() or {}
  h.dispose()
  return {
    spawn_to_first_snap_ms = t_first_snap ~= nil and (t_first_snap - t_select) * 1000 or -1,
    spawn_to_first_move_ms = t_first_move ~= nil and (t_first_move - t_select) * 1000 or -1,
    spawn_dead_freeze_ms = (t_first_snap ~= nil and t_first_move ~= nil) and (t_first_move - t_first_snap) * 1000 or -1,
    early_joystick_applied = early_dir_sent_after_hud,
    spawn_create_unit_count = spawn_creates,
    spawn_create_unit_cpu_ms = spawn_cpu_ms,
    pool_hits = tel.pool_hits or 0,
    pool_misses = tel.pool_misses or 0,
  }
end

-- 场景 C：复活首帧 Handover + 对象池复用 + 渲染重建开销（先玩一段时间再经 GM 触发确定性阵亡并复活）。
local function measure_revive_and_pool(one_way_ms, jitter_ms)
  return ArenaHelpers.with_gm_enabled(function()
    local h = create_harness({ one_way_ms = one_way_ms, jitter_ms = jitter_ms })
    h.step(0.15)
    assert(ClientApp.Bootstrap.input():select_color(4))
    -- 走过 3s 出生保护期，并在战场积累渲染对象。
    h.step(3.25)

    local sig = h.fake.local_player:GetCustomEventSignal(Config.EVENTS.GM)
    sig:Fire({ action = "quick.kill" })
    h.step(0.25)
    local v0 = ClientApp.Bootstrap.view()
    if v0 == nil or v0.local_player == nil or v0.local_player.revive == nil then
      h.dispose()
      return { skipped = true, reason = "kill_did_not_enter_revive_waiting" }
    end

    local uis = h.engine.user_input_service
    local guard_deadline = h.now() + 10.0
    while h.now() < guard_deadline do
      local v = ClientApp.Bootstrap.view()
      local rev = v and v.local_player and v.local_player.revive
      if rev == nil or rev.remaining_ticks <= 3 then break end
      h.step(0.05)
    end
    local t_revive_wait_end = h.now()
    local creates_before = h.stats.create_unit_calls
    local cpu_before = h.stats.create_unit_cpu_ms
    local tel_before = ClientApp.Bootstrap.telemetry() or {}
    local t_first_snap, t_first_move, revive_creates, revive_cpu_ms = nil, nil, 0, 0
    local first_x, first_y = nil, nil
    local early_dir = false

    h.hooks.on_cmd_sent = function(msg)
      if msg.type == MT.DIRECTION_INPUT and (msg.direction_x ~= 0 or msg.direction_y ~= 0) then
        early_dir = true
      end
    end
    uis.JoystickStart:Fire()
    uis.JoystickMove:Fire(0, 1, 1)

    local deadline = h.now() + 1.0
    while h.now() < deadline and t_first_move == nil do
      h.step(CLIENT_FRAME_S, function(now)
        local s = find_local_snake(ClientApp.Bootstrap.view())
        if s ~= nil then
          if t_first_snap == nil then
            t_first_snap = now
            first_x, first_y = s.x_m, s.y_m
            revive_creates = h.stats.create_unit_calls - creates_before
            revive_cpu_ms = h.stats.create_unit_cpu_ms - cpu_before
          else
            local dx, dy = s.x_m - first_x, s.y_m - first_y
            if dx * dx + dy * dy > 1e-4 then
              t_first_move = now
            end
          end
        end
      end)
    end
    uis.JoystickEnd:Fire()
    local tel_after = ClientApp.Bootstrap.telemetry() or {}
    h.dispose()
    return {
      skipped = false,
      revive_to_first_snap_ms = t_first_snap ~= nil and (t_first_snap - t_revive_wait_end) * 1000 or -1,
      revive_dead_freeze_ms = (t_first_snap ~= nil and t_first_move ~= nil) and (t_first_move - t_first_snap) * 1000 or -1,
      early_joystick_applied = early_dir,
      revive_create_unit_count = revive_creates,
      revive_create_unit_cpu_ms = revive_cpu_ms,
      pool_hits_delta = (tel_after.pool_hits or 0) - (tel_before.pool_hits or 0),
      pool_misses_delta = (tel_after.pool_misses or 0) - (tel_before.pool_misses or 0),
    }
  end)
end

-- 场景 D：AOI 50m 边界摆动抖动压测（构造一条远端蛇在距本地蛇 49.5m <-> 50.5m 往返 10 次，测 CreateUnit 次数）。
local function measure_aoi_boundary_churn()
  local ArenaViewApi = require("client.arena_view.api")
  local H = require("tests.support.arena_test_helpers")
  local fake = FakeHost.new()
  fake:install()
  local _, restore_engine = FakeWorld.install_engine(fake, { x = 1280, y = 720 })
  local create_count = 0
  local raw_create = _G.World.CreateUnit
  _G.World.CreateUnit = function(world, ut, vals)
    if ut == "RenderUnit" then create_count = create_count + 1 end
    return raw_create(world, ut, vals)
  end

  local fac = assert(ClientApp.Bootstrap.create_visual_factory())
  local av = assert(ArenaViewApi.ArenaView.new({ local_account_id = "acc-1", factory = fac }))
  local local_s = H.make_snake({ entity_id = 1, account_id = "acc-1", x_m = 0, y_m = 0, segments = { { x_m = -1, y_m = 0 } } })
  local far_s = H.make_snake({
    entity_id = 2, account_id = "acc-2", x_m = 49.5, y_m = 0,
    segments = { { x_m = 48.5, y_m = 0 }, { x_m = 47.5, y_m = 0 }, { x_m = 46.5, y_m = 0 } },
  })
  -- 预热首帧。
  assert(av:receive_message(H.make_snapshot({ seq = 1, tick = 3, snakes = { local_s, far_s } })))
  local base_creates = create_count
  -- 模拟 10 轮实体反复离开又进入（表现客户端对象池效果）。
  for round = 1, 10 do
    assert(av:receive_message(H.make_snapshot({ seq = round * 2, tick = (round * 2) * 3, snakes = { local_s } })))
    assert(av:receive_message(H.make_snapshot({ seq = round * 2 + 1, tick = (round * 2 + 1) * 3, snakes = { local_s, far_s } })))
  end
  local churn_creates = create_count - base_creates
  local pool_hits = fac._pool_hits or 0
  local pool_misses = fac._pool_misses or 0
  av:dispose()
  _G.World.CreateUnit = raw_create
  restore_engine()
  fake:uninstall()
  return {
    churn_create_unit_count = churn_creates,
    pool_hits = pool_hits,
    pool_misses = pool_misses,
  }
end

local function collect_field(list, field)
  local out = {}
  for i = 1, #list do out[i] = list[i][field] end
  return out
end

local function run_suite(runs)
  local profiles = {
    { name = "lan_0ms", one_way_ms = 0, jitter_ms = 0 },
    { name = "net_50ms_j15", one_way_ms = 25, jitter_ms = 7.5 },
  }
  local report = { runs = runs, profiles = {}, spawn = {}, revive = {}, aoi_churn = {} }

  for _, prof in ipairs(profiles) do
    local all_recs, total_err = {}, 0
    local srv_cpus, cli_cpus = {}, {}
    for r = 1, runs do
      local phase = ((r - 1) / runs) * (SERVER_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
      local res = assert(measure_steady_steering(prof.one_way_ms, prof.jitter_ms, 8, phase))
      for i = 1, #res.records do all_recs[#all_recs + 1] = res.records[i] end
      total_err = total_err + res.errors
      srv_cpus[#srv_cpus + 1] = res.avg_srv_step_cpu_ms
      cli_cpus[#cli_cpus + 1] = res.avg_cli_frame_cpu_ms
    end
    report.profiles[prof.name] = {
      samples = #all_recs,
      errors = total_err,
      sample_to_send_ms = summarize(collect_field(all_recs, "sample_to_send_ms")),
      uplink_ms = summarize(collect_field(all_recs, "uplink_ms")),
      srv_queue_tick_ms = summarize(collect_field(all_recs, "srv_queue_tick_ms")),
      snap_cadence_ms = summarize(collect_field(all_recs, "snap_cadence_ms")),
      downlink_ms = summarize(collect_field(all_recs, "downlink_ms")),
      snap_to_photon_ms = summarize(collect_field(all_recs, "snap_to_photon_ms")),
      logic_ms = summarize(collect_field(all_recs, "logic_ms")),
      net_and_interp_ms = summarize(collect_field(all_recs, "net_and_interp_ms")),
      total_c2p_ms = summarize(collect_field(all_recs, "total_c2p_ms")),
      phase_lag_ms = summarize(collect_field(all_recs, "phase_lag_ms")),
      server_step_cpu_ms = summarize(srv_cpus),
      client_frame_cpu_ms = summarize(cli_cpus),
    }
  end

  local spawn_snap, spawn_move, spawn_freeze, spawn_creates, spawn_cpu = {}, {}, {}, {}, {}
  local early_ok = 0
  for r = 1, runs do
    local pre = ((r - 1) % 3) * SERVER_STEP_S
    local s = measure_spawn_handover(25, 0, pre)
    spawn_snap[#spawn_snap + 1] = s.spawn_to_first_snap_ms
    spawn_move[#spawn_move + 1] = s.spawn_to_first_move_ms
    spawn_freeze[#spawn_freeze + 1] = s.spawn_dead_freeze_ms
    spawn_creates[#spawn_creates + 1] = s.spawn_create_unit_count
    spawn_cpu[#spawn_cpu + 1] = s.spawn_create_unit_cpu_ms
    if s.early_joystick_applied then early_ok = early_ok + 1 end
  end
  report.spawn = {
    runs = runs,
    to_first_snap_ms = summarize(spawn_snap),
    to_first_move_ms = summarize(spawn_move),
    dead_freeze_ms = summarize(spawn_freeze),
    early_joystick_applied_ratio = early_ok / runs,
    create_unit_count = summarize(spawn_creates),
    create_unit_cpu_ms = summarize(spawn_cpu),
  }

  report.revive = measure_revive_and_pool(25, 0)
  report.aoi_churn = measure_aoi_boundary_churn()
  return report
end

local function fmt(s)
  return string.format("p50=%.1f p95=%.1f [%.1f..%.1f]", s.p50, s.p95, s.min, s.max)
end

local function print_report(r)
  print("=== Click-to-Photon Latency Benchmark (runs=" .. tostring(r.runs) .. ") ===")
  for _, name in ipairs({ "lan_0ms", "net_50ms_j15" }) do
    local p = r.profiles[name]
    print(string.format("\n[%s] samples=%d errors=%d", name, p.samples, p.errors))
    print("  1. Input sample->send : " .. fmt(p.sample_to_send_ms) .. " ms")
    print("  2. Uplink network     : " .. fmt(p.uplink_ms) .. " ms")
    print("  3. Server queue+tick  : " .. fmt(p.srv_queue_tick_ms) .. " ms  (step CPU " .. fmt(p.server_step_cpu_ms) .. " ms)")
    print("  4. Snapshot cadence   : " .. fmt(p.snap_cadence_ms) .. " ms")
    print("  5. Downlink network   : " .. fmt(p.downlink_ms) .. " ms")
    print("  6. Snap->Photon       : " .. fmt(p.snap_to_photon_ms) .. " ms  (frame CPU " .. fmt(p.client_frame_cpu_ms) .. " ms)")
    print("  ==> Logic latency     : " .. fmt(p.logic_ms) .. " ms")
    print("  ==> Net+Interp latency: " .. fmt(p.net_and_interp_ms) .. " ms")
    print("  ==> TOTAL Click-Photon: " .. fmt(p.total_c2p_ms) .. " ms  (first 5deg response)")
    print("  ==> E2E Phase Lag     : " .. fmt(p.phase_lag_ms) .. " ms  (35deg turn minus physics)")
  end
  local sp = r.spawn
  print("\n[Spawn Handover @ RTT=50ms]")
  print("  select->first snap    : " .. fmt(sp.to_first_snap_ms) .. " ms")
  print("  select->first move    : " .. fmt(sp.to_first_move_ms) .. " ms")
  print("  first-packet freeze   : " .. fmt(sp.dead_freeze_ms) .. " ms")
  print(string.format("  early joystick kept   : %.0f%%", sp.early_joystick_applied_ratio * 100))
  print("  spawn CreateUnit cnt  : " .. fmt(sp.create_unit_count) .. "  (CPU " .. fmt(sp.create_unit_cpu_ms) .. " ms)")
  local rv = r.revive
  if rv.skipped then
    print("\n[Revive] skipped (" .. tostring(rv.reason) .. ")")
  else
    print("\n[Revive Handover @ RTT=50ms]")
    print(string.format("  revive->first snap=%.1f ms  freeze=%.1f ms  early_joy=%s  creates=%d (%.2f ms) pool_hits=%d",
      rv.revive_to_first_snap_ms, rv.revive_dead_freeze_ms, tostring(rv.early_joystick_applied),
      rv.revive_create_unit_count, rv.revive_create_unit_cpu_ms, rv.pool_hits_delta))
  end
  local ch = r.aoi_churn
  print(string.format("\n[AOI Churn 10x] CreateUnit=%d  pool_hits=%d  pool_misses=%d",
    ch.churn_create_unit_count, ch.pool_hits, ch.pool_misses))
end

local runs, out_path = 7, nil
local i = 1
while i <= #arg do
  if arg[i] == "--runs" and arg[i + 1] ~= nil then
    runs = assert(math.tointeger(tonumber(arg[i + 1])), "runs 必须是整数")
    i = i + 2
  elseif arg[i] == "--out" and arg[i + 1] ~= nil then
    out_path = arg[i + 1]
    i = i + 2
  else
    i = i + 1
  end
end

local report = run_suite(runs)
print_report(report)
if out_path ~= nil then
  local f = assert(io.open(out_path, "wb"))
  f:write(json.encode(report, { indent = true }))
  f:write("\n")
  f:close()
  print("\nSaved JSON report to " .. out_path)
end
