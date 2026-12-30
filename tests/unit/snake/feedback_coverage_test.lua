-- 反馈与手感冗余客观验收测试：零哑火全覆盖、注意力分层、150ms 技能预缓冲、TTC 预警、无敌盾临界与短定格。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ArenaViewApi = require("client.arena_view.api")
local UiKit = require("client.arena_panels.api")
local HUD_NODE_COUNT = require("tests.support.skill_ui_expectations").hud_node_count
local ClientApp = require("client.gate.api")
local FakeHost = require("tests.support.fake_host")
local FakeWorld = require("tests.support.fake_world")
local FakeUiFactory = require("tests.support.fake_ui_factory")
local H = require("tests.support.arena_test_helpers")

local ArenaView, VC = ArenaViewApi.ArenaView, ArenaViewApi.Config
local Bootstrap = ClientApp.Bootstrap
local ET, SKILLS, CAUSES = Protocol.EVENT_TYPES, Protocol.SKILLS, Protocol.DEATH_CAUSES
local PICKUPS, TICK_RATE = Protocol.PICKUP_KINDS, Kernel.Config.TICK_RATE

local function make_live_snap(seq, tick, snakes, pickups, local_extra)
  local lp = {
    account_id = "acc-hero", entity_id = 1,
    gold_beans = 0, paradise_coins = 0,
    lifetime_revive_count = 0, session_revive_count = 0,
    upgrades = { SIZE = 0, SPEED = 0, MAGNET = 0, SNAKE_BODY = 0, REVIVE_TIME_CARD = 0 },
  }
  if type(local_extra) == "table" then
    for k, v in pairs(local_extra) do lp[k] = v end
  end
  return H.make_snapshot({
    seq = seq, tick = tick, snakes = snakes or {}, pickups = pickups or {}, local_player = lp,
  })
end

local function make_snake(eid, x, y, opts)
  opts = opts or {}
  return H.make_snake({
    entity_id = eid, kind = opts.kind or Protocol.ENTITY_KINDS.PLAYER,
    account_id = opts.account_id or H.NIL, color_index = opts.color_index or 1,
    x_m = x, y_m = y, heading_rad = opts.heading_rad or 0,
    score = opts.score or 10, held_skill = opts.held_skill,
    attributes = {
      size_tier = opts.size_tier or 0, speed_tier = opts.speed_tier or 0, magnet_tier = opts.magnet_tier or 0,
    },
    buffs = {
      protection_ticks = opts.protection_ticks or 0,
      golden_bell_ticks = opts.golden_bell_ticks or 0,
      speed_boots_ticks = opts.speed_boots_ticks or 0,
      giantize_ticks = opts.giantize_ticks or 0,
      vacuum_ticks = opts.vacuum_ticks or 0,
      mud_slowed = opts.mud_slowed == true,
    },
    segments = opts.segments or { { x_m = x - 1.0, y_m = y }, { x_m = x - 2.0, y_m = y } },
  })
end

local function make_pickup(eid, kind, x, y)
  return {
    entity_id = eid, pickup_kind = kind, x_m = x, y_m = y,
    pool = Protocol.PICKUP_POOLS.NATURAL,
  }
end

local function collect_cues(av)
  local list, n = av:drain_feedback_cues()
  local out = {}
  for i = 1, n do
    local c = list[i]
    out[i] = {
      cue_type = c.cue_type, tier = c.tier, event_type = c.event_type,
      effect_id = c.effect_id, audio_id = c.audio_id, is_2d = c.is_2d,
      pulse_target = c.pulse_target, kill_streak = c.kill_streak, cause = c.cause, hold_s = c.hold_s,
    }
  end
  return out
end

local function has_cue(cues, field, val)
  for i = 1, #cues do
    if cues[i][field] == val then return true, cues[i] end
  end
  return false, nil
end

describe("核心体验四大切片与反馈冗余客观验收", function()
  it("验收 1：全部非榜单事件、10 技能施放、3 类命中与 9 种死因实现零哑火且全配有效资源", function()
    for key, uri in pairs(VC.EFFECTS) do
      assert.is_string(uri, key)
      assert.is_not_nil(uri:match("^official://effect/%d+$"), "非法特效资源: " .. key)
    end
    for key, uri in pairs(VC.AUDIO) do
      assert.is_string(uri, key)
      assert.is_not_nil(uri:match("^official://audio/%d+$"), "非法音频资源: " .. key)
    end

    local av = ArenaView.new({ local_account_id = "acc-hero" })
    assert.is_true(av:receive_message(make_live_snap(1, 10, { make_snake(1, 0, 0, { account_id = "acc-hero" }) })))
    av:drain_feedback_cues()

    local seq = 2
    local function send_ev(ev)
      ev.tick = ev.tick or (10 + seq)
      local msg = assert(Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, seq, { events = { ev } }))
      seq = seq + 1
      local accepted, err = av:receive_message(msg)
      assert.is_false(accepted)
      assert.is_nil(err)
      return collect_cues(av)
    end

    -- 1. 拾取三类（食物/属性/技能）
    for _, kind in ipairs({ PICKUPS.FOOD1, PICKUPS.SPEED_PICKUP, PICKUPS.FIRE_RING }) do
      local cues = send_ev({
        event_type = ET.PICKUP, entity_id = 1, pickup_id = 100 + seq,
        pickup_kind = kind, x_m = 0, y_m = 0, score_delta = 1,
      })
      assert.is_true(#cues >= 2, "PICKUP 哑火: " .. kind)
      assert.is_true(has_cue(cues, "cue_type", "audio"), kind)
      assert.is_true(has_cue(cues, "cue_type", "hud_pulse"), kind)
    end

    -- 2. 全部 10 种技能施放（含 4 自身 Buff + 6 攻击/区域技能）
    for _, skill in pairs(SKILLS) do
      local cues = send_ev({
        event_type = ET.SKILL_CAST, entity_id = 1, skill = skill,
        x_m = 1, y_m = 0, heading_rad = 0,
      })
      assert.is_true(#cues >= 2, "SKILL_CAST 哑火: " .. skill)
      assert.is_true(has_cue(cues, "cue_type", "effect"), skill)
      assert.is_true(has_cue(cues, "cue_type", "audio"), skill)
    end

    -- 3. 全部 4 类技能命中（AutoTurret / Scalpel / DisguiseMine / MudSwamp）
    for _, skill in ipairs({ SKILLS.AUTO_TURRET, SKILLS.SCALPEL, SKILLS.DISGUISE_MINE, SKILLS.MUD_SWAMP }) do
      local cues = send_ev({
        event_type = ET.SKILL_HIT, entity_id = 2, victim_id = 1,
        skill = skill, x_m = 2, y_m = 0, score_delta = -2,
      })
      assert.is_true(#cues >= 2, "SKILL_HIT 哑火: " .. skill)
      assert.is_true(has_cue(cues, "cue_type", "effect"), skill)
      assert.is_true(has_cue(cues, "cue_type", "audio"), skill)
    end

    -- 4. 其余逻辑事件（SKILL_EXPIRE / KILL 连杀 / DROP / SPAWN / REVIVE / PURCHASE_RESULT）
    assert.is_true(#send_ev({ event_type = ET.SKILL_EXPIRE, entity_id = 1, skill = SKILLS.GOLDEN_BELL, x_m = 0, y_m = 0 }) >= 1)
    assert.is_true(#send_ev({ event_type = ET.SKILL_EXPIRE, entity_id = 1, skill = SKILLS.SPEED_BOOTS, x_m = 0, y_m = 0 }) >= 1)
    local kill1 = send_ev({ event_type = ET.KILL, killer_id = 1, victim_id = 2, cause = CAUSES.SNAKE_BODY })
    assert.is_true(has_cue(kill1, "cue_type", "camera_shake") and has_cue(kill1, "cue_type", "kill_banner"))
    local kill2 = send_ev({ event_type = ET.KILL, killer_id = 1, victim_id = 3, cause = CAUSES.FIRE_RING })
    local ok_b, banner = has_cue(kill2, "cue_type", "kill_banner")
    assert.is_true(ok_b and banner.kill_streak == 2)
    assert.is_true(#send_ev({
      event_type = ET.DROP, pickup_id = 901, pickup_kind = PICKUPS.FOOD10, x_m = 0, y_m = 0, source_entity_id = 2,
    }) >= 2)
    assert.is_true(#send_ev({
      event_type = ET.SPAWN, entity_id = 1, kind = Protocol.ENTITY_KINDS.PLAYER,
      account_id = "acc-hero", color_index = 1, x_m = 0, y_m = 0, heading_rad = 0, protection_ticks = 90,
    }) >= 2)
    assert.is_true(#send_ev({
      event_type = ET.REVIVE, entity_id = 1, account_id = "acc-hero", mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
      x_m = 0, y_m = 0, heading_rad = 0, protection_ticks = 90, score = 10,
      session_revive_count = 1, lifetime_revive_count = 1,
    }) >= 2)
    assert.is_true(#send_ev({
      event_type = ET.PURCHASE_RESULT, entity_id = 1, account_id = "acc-hero",
      request_id = "buy-1", product = Protocol.UPGRADES.SPEED, ok = true, level = 1, max_level = 30,
    }) >= 1)

    -- 5. 全部 9 种死因：既有死亡反馈路由，又有 RevivePanel 中文死因展示
    local panel_factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(panel_factory)
    panel:Init()
    panel:Relayout(1920, 1080)
    local cause_count = 0
    for _, cause in pairs(CAUSES) do
      cause_count = cause_count + 1
      local label = UiKit.RevivePanel.DEATH_CAUSE_TEXT[cause]
      assert.is_string(label, "缺少死因中文文案: " .. tostring(cause))
      assert.is_true(#label > 0)
      local cues = send_ev({ event_type = ET.DEATH, entity_id = 1, cause = cause, killer_id = 2, x_m = 0, y_m = 0 })
      assert.is_true(has_cue(cues, "cue_type", "death_hold") and has_cue(cues, "cue_type", "camera_shake"), cause)
      assert.are.equal(cause, av:view().local_death.cause)
      panel:Update({
        latest_tick = 50 + cause_count,
        local_death = { active = true, cause = cause },
        local_player = {
          entity_id = 1, account_id = "acc-hero", gold_beans = 0, paradise_coins = 0,
          lifetime_revive_count = 0, session_revive_count = 0,
          revive = {
            remaining_ticks = 180, total_ticks = 240, death_x_m = 0, death_y_m = 0,
            death_cause = cause, pre_death_score = 10, pre_death_segments = 1,
            available_modes = { Protocol.REVIVE_MODES.FREE },
          },
          shop = {},
        },
      })
      local dc_node = panel_factory.nodes.revive_death_cause
      assert.is_true(dc_node.Visible and dc_node.Text == label, cause)
    end
    assert.are.equal(9, cause_count)
    panel:dispose()
  end)

  it("验收 2：L0/L1/L2/L3 注意力降噪分层、即时拾取秒隐、实时技能解锁与护盾/TTC 临界预警", function()
    local av = ArenaView.new({ local_account_id = "acc-hero" })
    -- protection_ticks = 0 才处于可致命状态，触发 TTC <= 0.30s 动态危险预警。
    local hero = make_snake(1, 0, 0, { account_id = "acc-hero", protection_ticks = 0, speed_tier = 15 })
    local enemy = make_snake(2, 5.0, 0, {
      kind = Protocol.ENTITY_KINDS.NPC, heading_rad = math.pi / 2,
      segments = { { x_m = 5.0, y_m = 0.0 }, { x_m = 5.0, y_m = -1.0 } },
    })
    local pk = make_pickup(777, PICKUPS.FIRE_RING, 1.0, 0)
    assert.is_true(av:receive_message(make_live_snap(1, 10, { hero, enemy }, { pk })))
    av:drain_feedback_cues()

    -- TTC <= 0.30s 动态危险预警：主角 25m/s 直冲 5m 处敌蛇身，应触发 danger_active 与警告音。
    av:advance(1 / TICK_RATE)
    local v1 = av:view()
    assert.is_true(v1.local_steer.danger_active)
    assert.is_true(v1.local_steer.danger_ttc_s <= 0.30)
    local warn_cues = collect_cues(av)
    assert.is_true(has_cue(warn_cues, "cue_type", "audio"))

    -- 30Hz 实时 PICKUP 到达：地面拾取物秒隐，且在下一快照前本地技能已提前解锁。
    local pmsg = assert(Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, 2, {
      events = { {
        event_type = ET.PICKUP, tick = 11, entity_id = 1, pickup_id = 777,
        pickup_kind = PICKUPS.FIRE_RING, x_m = 1.0, y_m = 0, score_delta = 0,
      } },
    }))
    local p_acc, p_err = av:receive_message(pmsg)
    assert.is_false(p_acc)
    assert.is_nil(p_err)
    assert.are.equal(0, #av:view().pickups)
    assert.are.equal(SKILLS.FIRE_RING, av:view().snakes[1].held_skill)
    av:drain_feedback_cues()

    -- L1(15m)/L2(35m)/L3(60m) 注意力分层
    local layer_msg = assert(Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, 3, {
      events = {
        { event_type = ET.PICKUP, tick = 12, entity_id = 9, pickup_id = 801, pickup_kind = PICKUPS.FOOD1, x_m = 15, y_m = 0, score_delta = 1 },
        { event_type = ET.SKILL_CAST, tick = 12, entity_id = 9, skill = SKILLS.FIRE_RING, x_m = 15, y_m = 0, heading_rad = 0 },
        { event_type = ET.SKILL_CAST, tick = 12, entity_id = 10, skill = SKILLS.FIRE_RING, x_m = 35, y_m = 0, heading_rad = 0 },
        { event_type = ET.PICKUP, tick = 12, entity_id = 10, pickup_id = 802, pickup_kind = PICKUPS.FOOD1, x_m = 35, y_m = 0, score_delta = 1 },
        { event_type = ET.SKILL_CAST, tick = 12, entity_id = 11, skill = SKILLS.FIRE_RING, x_m = 60, y_m = 0, heading_rad = 0 },
      },
    }))
    local l_acc, l_err = av:receive_message(layer_msg)
    assert.is_false(l_acc)
    assert.is_nil(l_err)
    local lc = collect_cues(av)
    local has_l1_audio, has_l2_fx, has_l2_audio, has_l3 = false, false, false, false
    for i = 1, #lc do
      if lc[i].tier == 1 and lc[i].cue_type == "audio" and lc[i].is_2d == false then has_l1_audio = true end
      if lc[i].tier == 2 and lc[i].cue_type == "effect" then has_l2_fx = true end
      if lc[i].tier == 2 and lc[i].cue_type == "audio" then has_l2_audio = true end
      if lc[i].tier == 3 then has_l3 = true end
    end
    assert.is_true(has_l1_audio and has_l2_fx and not has_l2_audio and not has_l3)

    -- 无敌盾最后 0.8s 警告音与归零破盾音（先建立 >24 ticks 基线，再跌入 <=24 ticks 与归零）
    assert.is_true(av:receive_message(make_live_snap(4, 15, { make_snake(1, 0, 0, { account_id = "acc-hero", protection_ticks = 35 }) })))
    av:advance(1 / TICK_RATE)
    av:drain_feedback_cues()
    assert.is_true(av:receive_message(make_live_snap(5, 25, { make_snake(1, 0, 0, { account_id = "acc-hero", protection_ticks = 20 }) })))
    av:advance(1 / TICK_RATE)
    local shield_warn = collect_cues(av)
    assert.is_true(has_cue(shield_warn, "audio_id", VC.AUDIO.DangerWarning))
    assert.is_true(av:receive_message(make_live_snap(6, 45, { make_snake(1, 0, 0, { account_id = "acc-hero", protection_ticks = 0 }) })))
    av:advance(1 / TICK_RATE)
    local shield_break = collect_cues(av)
    assert.is_true(has_cue(shield_break, "audio_id", VC.AUDIO.ShieldBreak))

    -- 自适应阵亡短定格：普通 0.35s，满级减时卡(<=1.5s) 0.20s
    assert.is_near(0.35, ArenaView.resolve_death_hold_s(240), 1e-6)
    assert.is_near(0.20, ArenaView.resolve_death_hold_s(45), 1e-6)
  end)

  it("验收 3：宿主端 150ms 技能条件预缓冲、<=16.7ms 即时起手反馈、EffectUnit 池化、音效限流与可跳过短定格", function()
    local fake = FakeHost.new()
    fake:install()
    local state, restore_world = FakeWorld.install_engine(fake, { with_feedback_host = true })
    local sent = {}
    local cmd_re = fake:remote(Protocol.CHANNELS.COMMAND)
    local ev_re = fake:remote(Protocol.CHANNELS.EVENT)
    local snap_re = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    local orig_fire = cmd_re.FireServer
    cmd_re.FireServer = function(self, wire)
      local msg = Protocol.decode_payload(wire)
      if msg ~= nil then sent[#sent + 1] = msg end
      return orig_fire(self, wire)
    end

    local ok, err = Bootstrap.init({ auto_mount = true, local_account_id = "acc-hero" })
    assert.is_true(ok, tostring(err))
    local function step_frame(dt) fake.services.RunService.FrameUpdate:Fire(dt or (1 / 60)) end
    local function fire_snap(seq, tick, snakes, pickups, lp_extra)
      local w = assert(Protocol.encode_envelope(make_live_snap(seq, tick, snakes, pickups, lp_extra)))
      snap_re.OnClientEvent:Fire(w)
    end
    local function fire_ev(seq, tick, events)
      for i = 1, #events do events[i].tick = events[i].tick or tick end
      local msg = assert(Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, seq, { events = events }))
      ev_re.OnClientEvent:Fire(assert(Protocol.encode_envelope(msg)))
    end

    local function press_space()
      state.user_input_service.InputBegan:Fire({
        UserInputType = _G.Enums.UserInputType.Keyboard, KeyCode = _G.Enums.KeyCode.Space,
      }, false)
    end

    -- 1. 远离技能空手按键不缓冲（防误触）
    fire_snap(1, 10, { make_snake(1, 0, 0, { account_id = "acc-hero" }) },
      { make_pickup(500, PICKUPS.FIRE_RING, 20, 0) })
    step_frame(1 / 60)
    press_space()
    fire_ev(2, 11, { {
      event_type = ET.PICKUP, entity_id = 1, pickup_id = 500,
      pickup_kind = PICKUPS.FIRE_RING, x_m = 0, y_m = 0, score_delta = 0,
    } })
    step_frame(1 / 60)
    local casts_far = 0
    for i = 1, #sent do if sent[i].type == Protocol.MESSAGE_TYPES.CAST_SKILL then casts_far = casts_far + 1 end end
    assert.are.equal(0, casts_far)

    -- 2. 近场 <=4m 提前按技能进入 150ms 条件预缓冲，随后拾取到达自动释放且同帧产出起手音效（<=16.7ms）
    fire_snap(3, 12, { make_snake(1, 0, 0, { account_id = "acc-hero" }) },
      { make_pickup(501, PICKUPS.FIRE_RING, 2.0, 0) })
    step_frame(0.1)
    press_space()
    local audio_before = #state.audio_calls
    fire_ev(4, 13, { {
      event_type = ET.PICKUP, entity_id = 1, pickup_id = 501,
      pickup_kind = PICKUPS.FIRE_RING, x_m = 2.0, y_m = 0, score_delta = 0,
    } })
    step_frame(1 / 60)
    local casts_near = 0
    for i = 1, #sent do if sent[i].type == Protocol.MESSAGE_TYPES.CAST_SKILL then casts_near = casts_near + 1 end end
    assert.are.equal(1, casts_near)
    assert.is_true(#state.audio_calls > audio_before)
    local skill_btn, caption = state.by_name.skill_cast_button, state.by_name.skill_cast_caption
    assert.is_true(skill_btn.Visible and not skill_btn.TouchEnabled)

    -- 3. EffectUnit 池化复用与 SoundService 节流验证
    for k = 1, 6 do
      fire_ev(10 + k, 20 + k, {
        { event_type = ET.SKILL_CAST, entity_id = 1, skill = SKILLS.FIRE_RING, x_m = 0, y_m = 0, heading_rad = 0 },
        { event_type = ET.SKILL_CAST, entity_id = 2, skill = SKILLS.FIRE_RING, x_m = 4, y_m = 0, heading_rad = 0 },
        { event_type = ET.SKILL_CAST, entity_id = 3, skill = SKILLS.FIRE_RING, x_m = 6, y_m = 0, heading_rad = 0 },
      })
      step_frame(0.6)
    end
    local stats = assert(Bootstrap.feedback_stats())
    assert.is_true(skill_btn.Visible and caption.Text == "火环", "实时施放事件不能代替权威快照")
    assert.is_false(state.by_name.skill_cast_wave.Visible)
    assert.is_true(stats.effect_restarts > 0, "EffectUnit 未触发池化 Restart 复用")
    assert.is_true(stats.audio_throttled > 0, "SoundService 高频限流未生效")

    -- 4. 阵亡 0.35s 短定格：死后立即切 REVIVING 先停留在战场并展示死因横幅，点击/按键立即跳过进入复活面板
    fire_ev(30, 50, { { event_type = ET.DEATH, entity_id = 1, cause = CAUSES.WALL, x_m = 99, y_m = 0 } })
    assert.is_false(skill_btn.Visible or caption.Visible or state.by_name.skill_cast_wave.Visible)
    fire_snap(31, 50, {}, {}, {
      revive = {
        remaining_ticks = 240, total_ticks = 240, death_x_m = 99, death_y_m = 0,
        death_cause = "wall", pre_death_score = 10, pre_death_segments = 1,
        available_modes = { Protocol.REVIVE_MODES.FREE },
      },
    })
    step_frame(0.05)
    local revive_root = assert(state.by_name.revive_root)
    assert.is_false(revive_root.Visible, "短定格期不应立即弹出复活面板")
    assert.is_true(state.by_name.combat_banner_bg.Visible)
    -- 按键跳过短定格，下一帧立即打开复活面板并展示死因
    press_space()
    step_frame(1 / 60)
    assert.is_true(revive_root.Visible, "跳过短定格后应立即展示复活面板")
    assert.are.equal(UiKit.RevivePanel.DEATH_CAUSE_TEXT[CAUSES.WALL], state.by_name.revive_death_cause.Text)

    -- 5. 销毁零泄漏
    assert.is_true(Bootstrap.dispose())
    assert.are.equal(stats.effect_creates, stats.effect_destroys)
    restore_world()
    fake:uninstall()
  end)

  it("验收 4：HUD 成长脉冲零新增节点、平滑回落且无脉冲稳态零写入", function()
    local f = FakeUiFactory.new()
    local hud = UiKit.HudPanel.new(f)
    hud:Init()
    assert.are.equal(HUD_NODE_COUNT, f.create_count)
    hud:Relayout(1920, 1080)
    hud:Update(make_live_snap(1, 10, { make_snake(1, 0, 0, { account_id = "acc-hero" }) }))
    local score_node = assert(f.nodes.stat_score_value)
    local before_writes = score_node.set_color_calls
    hud:pulse_stat("score")
    assert.is_true(score_node.set_color_calls > before_writes)
    hud:advance_pulse(0.30)
    local settled_writes = score_node.set_color_calls
    hud:advance_pulse(0.05)
    assert.are.equal(settled_writes, score_node.set_color_calls)
    assert.are.equal(HUD_NODE_COUNT, f.create_count)
    hud:dispose()
  end)
end)
