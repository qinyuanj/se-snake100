-- 真实引擎宿主适配测试：入口启动、Players 生命周期、GM 事件、Task 异步与 UI/摇杆挂载。
local FakeServices = require("tests.support.fake_services")
local FakeWorld = require("tests.support.fake_world")
local H = require("tests.support.arena_test_helpers")
local HH = require("tests.support.host_test_helpers")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Host = require("server.gate.api").Host
local Boot = require("client.gate.api").Bootstrap
local Spoke = require("common.packages.spoke.api")
local UiKit = require("client.arena_panels.api")

local Config, DevConfig, UiLayout, UiTokens = Kernel.Config, Kernel.DevConfig, UiKit.Layout, UiKit.Tokens
local MSG, CH, SKILLS = Protocol.MESSAGE_TYPES, Protocol.CHANNELS, Protocol.SKILLS
local SNAP_TICKS, DT = Protocol.SNAPSHOT.INTERVAL_TICKS, 1 / Config.TICK_RATE
local SNAP_DT, ACC, AUTO = DT * SNAP_TICKS, { local_account_id = "acc-1" }, { auto_mount = true }
local ACC_AUTO = { local_account_id = "acc-1", auto_mount = true }
local ZUP = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 }
local VT_ON = { Visible = true, TouchEnabled = true }
local DISABLED_CORE_BTNS = { "JumpButton", "RollButton", "RushButton", "LiftButton", "BattleButton", "ResetButton" }
local SKILL_UI = require("tests.support.skill_ui_expectations").by_id
local with_studio, assert_fields, enc_env = HH.with_studio, H.assert_fields, Protocol.encode_envelope

local function eq(a, b, m) assert.are.equal(a, b, m) end

local function same(a, b, m) assert.are.same(a, b, m) end

local function ok_t(v, m) assert.is_true(v, m) end

local function lcounts(...)
  local r = {}
  for i = 1, select("#", ...) do r[i] = select(i, ...):listener_count() end
  return r
end

local function rect(node, exp, sh, lbl)
  local x, y, cur, d, s = 0, 0, assert(node, lbl), 0, node.Size
  while cur ~= nil and d < 32 do
    if cur.Position ~= nil then x, y = x + (cur.Position.x or 0), y + (cur.Position.y or 0) end
    cur, d = cur.Parent, d + 1
  end
  local a = { x = x, y = y, w = s and s.x or 0, h = s and s.y or 0 }
  if exp == nil then return a end
  local ey = exp.y
  if sh ~= nil then ey = sh - exp.y - exp.h end
  local e = { x = exp.x, y = ey, w = exp.w, h = exp.h }
  for _, k in ipairs({ "x", "y", "w", "h" }) do ok_t(math.abs(e[k] - a[k]) <= 0.51, lbl .. "." .. k) end
end

local function make_snap(seq, state, skill, score, x, y, omit)
  local s, snakes, lp, rev = seq or 1, {}, nil, nil
  if state ~= "revive" and state ~= "left" then
    snakes[1] = H.make_snake({
      entity_id = 7, color_index = 3, x_m = x or 0, y_m = y or 0, score = score or 5, held_skill = skill,
    })
  end
  if state == "revive" then
    rev = {
      remaining_ticks = 90, total_ticks = 180, death_x_m = x or 0, death_y_m = y or 0, available_modes = { "free" },
      death_cause = "wall", pre_death_score = 10, pre_death_segments = 1,
    }
  end
  if not omit and state ~= "left" then
    lp = {
      entity_id = 7, account_id = "acc-1", gold_beans = 0, paradise_coins = 0,
      lifetime_revive_count = 0, session_revive_count = 0, upgrades = ZUP, revive = rev,
    }
  end
  return H.make_snapshot({ seq = s, tick = s * SNAP_TICKS, snakes = snakes, local_player = lp })
end

local function intercept(node, fn, field)
  local b = {}
  for k, v in pairs(node) do b[k], node[k] = v, nil end
  setmetatable(node, { __index = b, __newindex = function(_, k, v)
    if field == nil or k == field then fn(k, v, b) end
    b[k] = v
  end })
  return b
end

local function fail_on(node, field, mode, err_msg)
  local refuse, st = true, { n = 0 }
  st.allow = function() refuse = false end
  intercept(node, function(_, v)
    if mode == "hide" and v ~= false then return end
    st.n = st.n + 1
    if (mode == "once" and st.n == 1) or (mode ~= "once" and mode ~= "count" and refuse) then
      error(err_msg or "引擎拒绝写入")
    end
  end, field)
  return st
end

local function patch(owner, key, val, is_err)
  local orig, v = owner[key], val
  if is_err then
    v = function() error(val) end
  end
  owner[key] = v
  return function() owner[key] = orig end
end

local function count_color_new()
  local orig, col = _G.Color.New, { calls = 0 }
  col.restore = patch(_G.Color, "New", function(r, g, b, a)
    col.calls = col.calls + 1
    return orig(r, g, b, a)
  end)
  return col
end

local function measure_gc_kb(fn, ...)
  collectgarbage("collect")
  collectgarbage("collect")
  collectgarbage("stop")
  local before, ran, failure = collectgarbage("count"), pcall(fn, ...)
  local growth = collectgarbage("count") - before
  collectgarbage("restart")
  ok_t(ran, tostring(failure))
  return growth
end

local function observe_flushes(on_check)
  local create, spawn, obs = Spoke.SpokeTree.create, Spoke.SpokeTree.spawn_manual, { flushes = 0, depth = 0 }
  local function instrument(tree, fault)
    if on_check ~= nil then
      local op = tree.has_pending
      tree.has_pending = function(self)
        on_check()
        return op(self)
      end
    end
    local of = tree.flush
    tree.flush = function(self)
      obs.flushes, obs.depth = obs.flushes + 1, obs.depth + 1
      local ok, err = pcall(of, self)
      obs.depth = obs.depth - 1
      if not ok then error(err, 0) end
    end
    return tree, fault
  end
  local stop_create = patch(Spoke.SpokeTree, "create", function(...) return instrument(create(...)) end)
  local stop_spawn = patch(Spoke.SpokeTree, "spawn_manual", function(...) return instrument(spawn(...)) end)
  obs.stop = function() stop_create(); stop_spawn() end
  return obs
end

local function rgba_t(c) return { r = c[1], g = c[2], b = c[3], a = c[4] or 255 } end

describe("真实引擎宿主接入与入口启动", function()
  local fake, engine, restore_engine, ps, rs

  before_each(function()
    Host.dispose()
    Boot.dispose()
    fake = HH.new_fake_host()
    fake:install()
    ps, rs = fake.players_service, fake.run_service
  end)

  after_each(function()
    if restore_engine ~= nil then restore_engine() end
    restore_engine, engine = nil, nil
    Host.dispose()
    Boot.dispose()
    fake:uninstall()
    package.loaded["server.main"], package.loaded["client.main"] = nil, nil
  end)

  local function boot(opts, hook, cfg)
    if type(hook) == "table" and hook[1] == nil then cfg, hook = hook, nil end
    cfg = cfg or {}
    Boot.dispose()
    if restore_engine ~= nil then restore_engine() end
    engine, restore_engine = FakeWorld.install_engine(fake, cfg.res)
    -- 保持无 _G.CFrame 语义以走内部预分配复用路径，守住零脏帧与按需冲刷各自的堆预算。
    _G.CFrame = nil
    local unhook
    if hook ~= nil then
      local raw, t = _G.World.CreateUnit, nil
      if type(hook) == "table" then t = hook[1] end
      unhook = patch(_G.World, "CreateUnit", function(w, ut, vals)
        if t == nil then return hook(raw, w, ut, vals) end
        local n, nm = raw(w, ut, vals), nil
        if type(vals) == "table" then nm = vals.Name end
        if type(n) == "table" and (ut == t or (type(t) == "table" and nm ~= nil and t[nm] ~= nil) or nm == t) then
          hook[2](n, vals)
        end
        return n
      end)
    end
    if cfg.host then
      if cfg.gm_mount then HH.mount_with_gm() else ok_t(Host.mount()) end
      fake:add_player(fake.local_player)
    end
    if opts == false then return engine, unhook end
    local ok, err
    if cfg.gm then
      ok, err = with_studio(function() return Boot.init(opts) end)
    else
      ok, err = Boot.init(opts)
    end
    ok_t(ok, err)
    return engine, unhook
  end

  local function adv(dt, n)
    local d = dt or DT
    for _ = 1, n or 1 do fake:advance_frame(d) end
  end

  local function send_cmd(msg, dt)
    fake:remote(CH.COMMAND):FireServer(assert(enc_env(msg)))
    if dt ~= nil then fake:advance_time(dt) end
  end

  local function latest_snap() return assert(HH.latest_snapshot_any(fake, fake.local_player)) end

  local function enter_select(color)
    send_cmd(H.enter_message(1, "enter-1"))
    send_cmd(H.select_color_message(2, "color-1", color or 3), SNAP_DT)
    return latest_snap()
  end

  local function drive_revive(wait_alive)
    if not wait_alive then
      HH.wait_until_revive_waiting(fake, fake.local_player)
      return latest_snap()
    end
    local lim = Config.REVIVE.WAIT_MAX_S
    for _ = 1, math.ceil(lim * Config.TICK_RATE / SNAP_TICKS) do
      fake:advance_time(SNAP_DT)
      local s = latest_snap()
      if s.local_player ~= nil and ((s.local_player.revive == nil) == (wait_alive == true)) then return s end
    end
    error("玩家未在预期时间内切换复活状态")
  end

  local function snap(seq, state, skill, score, dt, x, y, omit)
    fake:remote(CH.SNAPSHOT):FireAllClients(assert(enc_env(make_snap(seq, state, skill, score, x, y, omit))))
    if dt ~= nil then fake:advance_frame(dt) end
  end

  local function push_board(seq, board, ver, value)
    local w = assert(Protocol.encode(Protocol.new_message(MSG.LEADERBOARD, seq, {
      board = board, data_version = ver, entries = { { rank = 1, account_id = "acc-1", value = value } },
    })))
    fake:remote(CH.LEADERBOARD).OnClientEvent:Fire(w)
    return w
  end

  local function assert_no_subs()
    eq(0, rs.FrameUpdate:listener_count())
    for ch, rem in pairs(fake.remote_events) do
      if ch ~= CH.COMMAND then eq(0, rem.OnClientEvent:listener_count(), ch) end
    end
  end

  local function req(name, live)
    local n = engine:find(name)
    if live then n = engine:find_live(name) end
    return (assert(n, name))
  end

  local function click(name, live, mode)
    req(name, live).OnClicked:Fire(fake.local_player)
    if mode == "snap" then fake:advance_time(SNAP_DT) end
    if type(mode) == "number" then fake:advance_frame(mode) end
  end

  local function expect_ui(flat, live)
    for i = 1, #flat, 2 do
      local ref, exp = flat[i], flat[i + 1]
      local n, lbl = ref, tostring(ref)
      if type(ref) == "string" then n = engine:find(ref) end
      if type(ref) == "string" and live then n = engine:find_live(ref) end
      if exp == H.NIL then assert.is_nil(n, lbl) end
      if exp == "*" then assert.is_not_nil(n, lbl) end
      if type(exp) == "table" and exp ~= H.NIL then assert_fields(assert(n, lbl), exp, lbl) end
      if type(exp) == "boolean" then eq(exp, assert(n, lbl).Visible, lbl) end
      if type(exp) == "string" and exp ~= "*" then eq(exp, assert(n, lbl).Text, lbl) end
    end
  end

  local function collect_cmds(msg_type)
    local out = {}
    fake:remote(CH.COMMAND).OnServerEvent:Connect(function(_, payload)
      local m = Protocol.decode(payload)
      if m ~= nil and (msg_type == nil or m.type == msg_type) then out[#out + 1] = m end
    end)
    return out
  end

  local function js_enabled()
    return engine.starter_gui:GetCoreGuiEnabled(_G.Enums.CoreGuiType.Joystick)
  end

  local function jump_enabled()
    return engine.starter_gui:GetCoreGuiEnabled(_G.Enums.CoreGuiType.JumpButton)
  end

  local function js_lcounts()
    local u = engine.user_input_service
    return lcounts(u.JoystickStart, u.JoystickMove, u.JoystickEnd)
  end

  local function jump_lcount()
    return engine.user_input_service.ClickEggyJump:listener_count()
  end

  local function skill_btn() return req("skill_cast_button") end

  local function skill_btn_ready()
    local n = engine:find("skill_cast_button")
    return n ~= nil and n.Visible == true and n.TouchEnabled == true
  end

  local function click_skill_btn() skill_btn().OnClicked:Fire(fake.local_player) end

  local function assert_no_jump_native()
    eq(0, jump_lcount(), "ClickEggyJump 不再订阅")
    assert.is_false(jump_enabled(), "JumpButton 全模式永久禁用")
  end

  local function assert_skill_ui(skill, pending)
    local n, icon, cap = skill_btn(), req("skill_cast_icon"), req("skill_cast_caption")
    local meta = assert(SKILL_UI[skill], tostring(skill))
    same({ true, not pending, true, true, UiTokens.ASSET.CIRCLE, meta[2], meta[1] }, {
      n.Visible, n.TouchEnabled, icon.Visible, cap.Visible, n.Image, icon.Image, cap.Text,
    }, tostring(skill))
  end

  local function input_lcounts()
    local u = engine.user_input_service
    return lcounts(u.JoystickStart, u.JoystickMove, u.JoystickEnd, u.InputBegan, u.InputEnded)
  end

  local function key_obj(key_name, input_type)
    local E = _G.Enums
    return {
      UserInputType = input_type ~= nil and input_type or E.UserInputType.Keyboard,
      KeyCode = type(key_name) == "string" and E.KeyCode[key_name] or key_name,
    }
  end

  local function key_down(key_name, processed, input_type)
    engine.user_input_service.InputBegan:Fire(key_obj(key_name, input_type), processed == true)
  end

  local function key_up(key_name, processed, input_type)
    engine.user_input_service.InputEnded:Fire(key_obj(key_name, input_type), processed == true)
  end

  local function assert_no_custom_js()
    assert.is_nil(engine:find("joystick_move"))
    assert.is_nil(engine:find("joystick_move_knob"))
  end

  local function assert_no_custom_skill_btn()
    for _, name in ipairs({
      "btn_cast_skill", "btn_cast_skill_text", "hud_skill_bg", "skill_caption", "skill_slot_bg", "skill_icon", "skill_name",
    }) do
      assert.is_nil(engine:find(name), name)
    end
  end

  local function assert_disabled_core_gui()
    local cgt = _G.Enums.CoreGuiType
    for _, k in ipairs(DISABLED_CORE_BTNS) do
      assert.is_false(engine.starter_gui:GetCoreGuiEnabled(cgt[k]), k)
    end
  end

  local function fail_core_gui_toggle(gui_key, mode, want_enabled, err_msg)
    local sg, cgt = engine.starter_gui, _G.Enums.CoreGuiType
    local target = cgt[gui_key]
    local orig, refuse, st = sg.SetCoreGuiEnabled, true, { n = 0 }
    st.allow = function() refuse = false end
    st.restore = function() sg.SetCoreGuiEnabled = orig end
    sg.SetCoreGuiEnabled = function(self, gui_type, enabled)
      if gui_type == target and (want_enabled == nil or enabled == want_enabled) then
        st.n = st.n + 1
        if (mode == "once" and st.n == 1) or (mode ~= "once" and refuse) then
          error(err_msg or ("引擎拒绝切换原生控件 " .. gui_key))
        end
      end
      return orig(self, gui_type, enabled)
    end
    return st
  end

  local function fail_js_toggle(mode, want_enabled, err_msg)
    return fail_core_gui_toggle("Joystick", mode, want_enabled, err_msg or "引擎拒绝切换原生摇杆")
  end

  local function mount_joystick(with_snap)
    local dirs = {}
    boot(false)
    fake:remote(CH.COMMAND).OnServerEvent:Connect(function(_, payload)
      local m = assert(Protocol.decode(payload))
      if m.type == MSG.DIRECTION_INPUT then dirs[#dirs + 1] = { m.direction_x, m.direction_y } end
    end)
    ok_t(Boot.init(ACC_AUTO))
    assert_no_custom_js()
    assert_disabled_core_gui()
    same({ false, { 1, 1, 1 } }, { js_enabled(), js_lcounts() })
    if with_snap then
      snap(1)
      assert.is_true(js_enabled())
    end
    return engine.user_input_service, dirs
  end

  local OPS = {
    b = boot, s = snap, c = click, a = adv, u = expect_ui, p = push_board, e = enter_select, r = drive_revive,
    cmd = send_cmd, hd = Host.dispose, bd = Boot.dispose,
  }

  local function go(...)
    for i = 1, select("#", ...) do
      local op = select(i, ...)
      local k, u = op[1], engine ~= nil and engine.user_input_service or nil
      if OPS[k] ~= nil then OPS[k](table.unpack(op, 2, 9)) end
      if k == "hm" then ok_t(Host.mount()) end
      if k == "bi" then ok_t(Boot.init(op[2])) end
      if k == "t" then fake:advance_time(op[2]) end
      if k == "add" then fake:add_player(op[2]) end
      if k == "rem" then fake:remove_player(op[2]) end
      if k == "f" then op[2]:Fire(table.unpack(op, 3, 5)) end
      if k == "m" then op[2][op[3]](op[2], table.unpack(op, 4, 6)) end
      if k == "js" or k == "jd" then u.JoystickStart:Fire() end
      if k == "jd" then u.JoystickMove:Fire(op[2] or 1, op[3] or 0, op[4] == nil and 1 or op[4]) end
      if k == "jm" then u.JoystickMove:Fire(op[2], op[3], op[4]) end
      if k == "je" then u.JoystickEnd:Fire() end
    end
  end

  it("操作设置从默认手位打开，纯图标只隐藏名签且本次会话保持", function()
    boot(ACC_AUTO, { res = { x = 1920, y = 1080 } })
    snap(1, nil, SKILLS.INK_BOMB)
    local button = skill_btn()
    ok_t(js_enabled())
    same({ 1540, 164, 264, 264 }, { button.Position.x, button.Position.y, button.Size.x, button.Size.y })
    expect_ui({ "btn_settings", VT_ON, "skill_cast_badge", true })
    click("btn_settings")
    expect_ui({
      "pref_size_text", "技能键：标准", "pref_hand_text", "右手技能", "pref_density_text", "信息：紧凑",
      "pref_caption_text", "独立名签", "pref_x_text", "水平 0", "pref_y_text", "垂直 0",
    })
    click("pref_caption")
    expect_ui({ "pref_caption_text", "纯图标", "skill_cast_caption", false, "skill_cast_badge", false })
    click("btn_settings")
    expect_ui({ "pref_caption", { Visible = false, TouchEnabled = false }, "hud_card_bg", true })
    snap(2, nil, SKILLS.INK_BOMB)
    same({ 1540, 164, 264, 264 }, { button.Position.x, button.Position.y, button.Size.x, button.Size.y })
    ok_t(skill_btn_ready())
    click("btn_settings")
    expect_ui({ "pref_caption_text", "纯图标" })
    click("pref_caption")
    expect_ui({ "skill_cast_caption", true, "skill_cast_badge", true })
  end)

  it("操作设置读写独立副本，尺寸、微调和完整属性重排在重进后保留", function()
    local saved = {
      skill_button_size = "超大", handedness = false, hud_density = {}, skill_caption_mode = 1,
      skill_button_offset = { x = 0 / 0, y = math.huge },
    }
    local options = { auto_mount = true, local_account_id = "acc-1", preference_store = {
      read = function() return saved end,
      write = function(_, value) saved = value end,
    } }
    local function enter()
      boot(options, { res = { x = 1920, y = 1080 } })
      snap(1, nil, SKILLS.INK_BOMB)
      click("btn_settings")
    end
    enter()
    expect_ui({
      "pref_size_text", "技能键：标准", "pref_hand_text", "右手技能", "pref_density_text", "信息：紧凑",
      "pref_caption_text", "独立名签", "pref_x_text", "水平 0", "pref_y_text", "垂直 0",
    })
    local count = #engine.created
    click("pref_size")
    eq(296, skill_btn().Size.x)
    click("pref_x_minus")
    click("pref_y_plus")
    click("pref_density")
    click("pref_caption")
    same({
      skill_button_size = "large", handedness = "right", hud_density = "full", skill_caption_mode = "icon_only",
      skill_button_offset = { x = -16, y = 16 },
    }, saved)
    eq(count, #engine.created)
    enter()
    expect_ui({ "pref_size_text", "技能键：大号", "pref_density_text", "信息：完整", "skill_cast_badge", false })
    local button = skill_btn()
    same({ 1508, 132, 296, 296 }, { button.Position.x, button.Position.y, button.Size.x, button.Size.y })
    click("btn_settings")
    local speed, value = req("stat_speed_caption"), req("stat_speed_value")
    ok_t(speed.Position.y >= value.Position.y + value.Size.y)
    saved.skill_button_offset.x, saved.skill_button_offset.y = 10000, -10000
    enter()
    expect_ui({ "pref_x_text", "水平 48", "pref_y_text", "垂直 -48" })
    click("pref_x_plus")
    click("pref_y_minus")
    expect_ui({ "pref_x_text", "水平 48", "pref_y_text", "垂直 -48" })
    options.preference_store.read = function() error("不可读") end
    options.preference_store.write = function() error("不可写") end
    enter()
    click("pref_size")
    click("btn_settings")
    eq(296, skill_btn().Size.x)
  end)

  it("操作设置镜像切换真实摇杆来源，四向转向、左手施放、回中与键盘接管", function()
    local native, dirs = mount_joystick(true)
    snap(2, nil, SKILLS.INK_BOMB)
    local casts, count = collect_cmds(MSG.CAST_SKILL), #engine.created
    native.JoystickMove:Fire(1, 0, 1)
    adv()
    click("btn_settings")
    click("pref_hand")
    assert.is_false(js_enabled())
    same({ 0, 0 }, dirs[#dirs], "切手清原生方向")
    local joy = req("right_joystick")
    eq("EUIJoystick", joy.unit_type)
    expect_ui({ joy, VT_ON, "pref_hand_text", "左手技能" })
    ok_t(joy.Position.x > skill_btn().Position.x + skill_btn().Size.x)
    for _, move in ipairs({ { 0, 0, -1 }, { 90, -1, 0 }, { 180, 0, 1 }, { 270, 1, 0 } }) do
      adv()
      joy.OnValueChanged:Fire(move[1], 1)
      assert_fields(dirs[#dirs], { H.near(move[2], 1e-6), H.near(move[3], 1e-6) })
    end
    click_skill_btn()
    key_down("Space")
    eq(1, #casts)
    adv()
    local events = #dirs
    native.JoystickMove:Fire(0, 1, 1)
    native.JoystickEnd:Fire()
    key_down("D")
    eq(events, #dirs, "原生事件不能覆盖右摇杆")
    joy.OnValueChanged:Fire(270, 0)
    same({ -1, 0 }, dirs[#dirs])
    adv()
    key_up("D")
    same({ 0, 0 }, dirs[#dirs])
    adv()
    joy.OnValueChanged:Fire(0, 1)
    adv()
    click("pref_hand")
    same({ 0, 0 }, dirs[#dirs], "切回清右摇杆方向")
    ok_t(js_enabled())
    expect_ui({ joy, { Visible = false, TouchEnabled = false } })
    adv()
    joy.OnValueChanged:Fire(180, 1)
    native.JoystickMove:Fire(-1, 0, 1)
    same({ 1, 0 }, dirs[#dirs])
    eq(count, #engine.created)
    eq(1, joy.OnValueChanged:listener_count())
    click("pref_hand")
    snap(3, "revive")
    adv()
    expect_ui({ joy, { Visible = false, TouchEnabled = false }, "btn_settings", false })
    events = #dirs
    joy.OnValueChanged:Fire(90, 1)
    native.JoystickMove:Fire(1, 0, 1)
    snap(4)
    eq(events, #dirs, "回场不读旧的原生快照")
    Boot.dispose()
    eq(0, joy.OnValueChanged:listener_count())
  end)

  it("操作设置读入左手偏好时，摇杆事件不可绑定则禁用换手并保留原生转向", function()
    local stored = { handedness = "left" }
    local options = { auto_mount = true, local_account_id = "acc-1", preference_store = {
      read = function() return stored end,
    } }
    local _, restore = boot(options, { "EUIJoystick", function(node) node.OnValueChanged = nil end })
    restore()
    snap(1, nil, SKILLS.INK_BOMB)
    click("btn_settings")
    expect_ui({ "pref_hand", { TouchEnabled = false }, "pref_hand_text", "右手技能" })
    ok_t(js_enabled())
    eq("left", stored.handedness)
    local directions = collect_cmds(MSG.DIRECTION_INPUT)
    engine.user_input_service.JoystickMove:Fire(1, 0, 1)
    eq(-1, directions[1].direction_x)
    boot(options)
    snap(1, nil, SKILLS.INK_BOMB)
    assert.is_false(js_enabled())
    expect_ui({ "right_joystick", VT_ON })
    ok_t(skill_btn().Position.x < req("right_joystick").Position.x)
  end)

  it("左手镜像先完整激活右摇杆全部关键属性，再关闭原生摇杆", function()
    local stored = { handedness = "left" }
    local options = { auto_mount = true, local_account_id = "acc-1", preference_store = {
      read = function() return stored end,
      write = function(_, value) stored = value end,
    } }
    local order = {}
    local eng = boot(options, { "EUIJoystick", function(node)
      intercept(node, function(k, v)
        if v == true and (k == "Enabled" or k == "TouchEnabled" or k == "Visible") then
          order[#order + 1] = k
        end
      end)
    end })
    local sg, cgt, orig = eng.starter_gui, _G.Enums.CoreGuiType, eng.starter_gui.SetCoreGuiEnabled
    sg.SetCoreGuiEnabled = function(self, gui_type, enabled)
      if gui_type == cgt.Joystick and enabled == false then order[#order + 1] = "native_off" end
      return orig(self, gui_type, enabled)
    end
    snap(1, nil, SKILLS.INK_BOMB)
    eq("native_off", order[#order], "必须最后关闭原生摇杆")
    local before = {}
    for i = 1, #order - 1 do before[order[i]] = true end
    same({ true, true, true }, { before.Enabled, before.TouchEnabled, before.Visible })
    assert.is_false(js_enabled())
    local joy = req("right_joystick")
    same({ true, true, true }, { joy.Enabled, joy.TouchEnabled, joy.Visible })
    sg.SetCoreGuiEnabled = orig
  end)

  it("右摇杆任一关键属性激活失败时立即回退右手技能与左原生摇杆", function()
    for _, field in ipairs({ "Enabled", "TouchEnabled", "Visible" }) do
      local stored = { handedness = "left" }
      local writes = {}
      local options = { auto_mount = true, local_account_id = "acc-1", preference_store = {
        read = function() return stored end,
        write = function(_, value) writes[#writes + 1] = value end,
      } }
      local block
      boot(options, { "EUIJoystick", function(node)
        block = fail_on(node, field, "hold", "拒绝 " .. field)
      end })
      snap(1, nil, SKILLS.INK_BOMB)
      ok_t(block.n >= 1, field)
      assert.is_true(js_enabled(), field .. " 失败后原生摇杆必须可用")
      local joy = req("right_joystick")
      assert.is_true(joy.Visible ~= true, field .. " 失败后右摇杆不得保持可见")
      assert.is_true(joy.TouchEnabled ~= true, field .. " 失败后右摇杆不得保持可触摸")
      eq("right", writes[#writes] and writes[#writes].handedness, field .. " 偏好回退右手")
      local directions = collect_cmds(MSG.DIRECTION_INPUT)
      engine.user_input_service.JoystickMove:Fire(1, 0, 1)
      eq(-1, directions[#directions] and directions[#directions].direction_x, field)
      click("btn_settings")
      expect_ui({ "pref_hand_text", "右手技能" })
    end
  end)

  it("入口挂载、envelope 拒错版本、ENTER_ROOM 重试、Host 生命周期、LOADING/Task/零 GM 与复活闭环", function()
    boot(false)
    package.loaded["server.main"], package.loaded["client.main"] = nil, nil
    ok_t(require("server.main"))
    same({ 1, 0 }, lcounts(fake.heartbeat, rs.FrameUpdate))
    ok_t(require("client.main"))
    assert_no_custom_js()
    assert_disabled_core_gui()
    same({ 1, { 1, 1, 1 }, false, true, true }, {
      rs.FrameUpdate:listener_count(), js_lcounts(),
      js_enabled(), Boot.view() ~= nil, Boot.input() ~= nil,
    })
    go(
      { "u", { "color_title", "*", "stat_score_caption", "*" } },
      { "hd" }, { "b", ACC, { host = true } }, { "e", 5 }, { "t", SNAP_DT }
    )
    local out = fake:outbound(CH.SNAPSHOT)
    local env, view = out[#out].payload, assert(Boot.view())
    local t0 = view.latest_tick
    same({ "table", Protocol.VERSION, "string", MSG.SNAPSHOT }, {
      type(env), env.version, type(env.wire), assert(Protocol.decode(env)).type,
    })
    fake:remote(CH.SNAPSHOT):FireAllClients({ version = Protocol.VERSION + 1, wire = env.wire })
    ok_t(view.latest_tick == t0 and engine.camera ~= nil)

    local orig_lp, store = fake.local_player, fake:account_store()

    local function remount(p, rec, gm)
      go({ "hd" }, { "bd" })
      if p ~= nil then
        fake:set_player(p)
        ps.LocalPlayer = p
      end
      if rec ~= nil then store.data["acc-1"] = rec end
      if gm then HH.mount_with_gm() else ok_t(Host.mount()) end
    end

    local function join_as(acc, color)
      local p = fake:make_player(acc)
      fake:set_player(p)
      fake:add_player(p)
      eq(acc, assert(enter_select(color).local_player).account_id)
      return p
    end

    go({ "hd" }, { "bd" }, { "rem", orig_lp }, { "bi", AUTO }, { "add", orig_lp }, { "hm" })
    local v2, enters = assert(Boot.view()), collect_cmds(MSG.ENTER_ROOM)
    assert.is_nil(v2.local_player)
    for _, st in ipairs({ { 0.5, 0 }, { 0.2, 1 } }) do
      adv(st[1])
      eq(st[2], #enters)
    end
    ok_t(assert(Boot.input()):select_color(4))
    go({ "t", SNAP_DT }, { "a", 0.7, 2 })
    ok_t(assert(v2.local_player).account_id == "acc-1" and #v2.snakes >= 1 and #enters == 1)

    remount(nil, HH.make_account_record(20, 100, nil, 0, 0))
    eq("loaded", Host.get_account_status("acc-1"))
    local first, n0 = enter_select(2), #fake:outbound(CH.SNAPSHOT)
    ok_t(first.local_player ~= nil and first.local_player.revive == nil and H.find_snake(latest_snap(), "acc-1") ~= nil)
    go({ "f", orig_lp.LoseClient }, { "rem", orig_lp }, { "t", SNAP_DT })
    ok_t(#fake:outbound(CH.SNAPSHOT) > n0 and H.find_snake(latest_snap(), "acc-1") == nil)
    local gm_s = orig_lp:GetCustomEventSignal(Config.EVENTS.GM)
    same({ 1, 1, 0, 0 }, lcounts(fake.heartbeat, ps.PlayerAdded, orig_lp.LoseClient, gm_s))
    local p_new = join_as("acc-new", 5)
    ok_t(Host.mount())
    eq(1, fake.heartbeat:listener_count())
    Host.dispose()
    eq(0, fake.heartbeat:listener_count())

    local cold = fake:make_player("cold-first")
    go({ "rem", p_new }, { "hm" }, { "add", cold }, { "f", cold.LoseClient }, { "rem", cold })
    same({ 1, 1, 0 }, lcounts(fake.heartbeat, ps.PlayerAdded, cold.LoseClient))
    fake:remove_player(join_as("cold-late-joiner", 8))

    local ep = coroutine.create(function() end)
    debug.setmetatable(ep, { __index = {
      UserId = "aV4hRPE8g+TBOOTX", LoseClient = FakeServices.Signal.new(),
      GetCustomEventSignal = function() return FakeServices.Signal.new() end,
    } })
    same({ "thread", "aV4hRPE8g+TBOOTX" }, { type(ep), ep.UserId })
    remount(ep)
    go({ "add", ep }, { "bi" })
    local sp, tok = enter_select(4), "_b64_YVY0aFJQRThnK1RCT09UWA"
    eq(tok, assert(sp.local_player).account_id)
    local ep_sn = assert(H.find_snake(sp, tok))
    assert_fields(ep_sn, { kind = Protocol.ENTITY_KINDS.PLAYER, entity_id = sp.local_player.entity_id })
    local v3 = assert(Boot.view())
    ok_t(#v3.snakes >= 1 and v3.local_player ~= nil)

    local sent = false
    store.on_call = function(op)
      if op == "GetAsync" and not sent then
        sent = true
        go(
          { "cmd", H.enter_message(1, "enter-during-loading") },
          { "cmd", H.select_color_message(2, "color-during-loading", 3) }
        )
      end
    end
    fake:remove_player(ep)
    remount(orig_lp)
    fake:add_player(orig_lp)
    same({ true, "loaded" }, { sent, Host.get_account_status("acc-1") })
    store.on_call = nil
    fake:advance_time(SNAP_DT)
    local during, loaded = latest_snap(), enter_select(3)
    ok_t(during.local_player == nil and #during.snakes == 0 and loaded.local_player ~= nil and #loaded.snakes >= 1)

    fake:remove_player(orig_lp)
    remount(nil, HH.make_account_record(20, 100, nil, 0, 0))
    fake:add_player(orig_lp)
    local s0 = enter_select(7)
    local eid, score0, events = s0.snakes[1].entity_id, s0.snakes[1].score, {}
    fake:remote(CH.EVENT).OnClientEvent:Connect(function(p)
      for _, ev in ipairs(assert(Protocol.decode(p)).events) do events[#events + 1] = ev end
    end)
    assert.is_nil(fake.remote_events[DevConfig.GM_CHANNEL])
    for _, pl in ipairs({
      { action = "score.set", target_id = eid, x_m = 12.5, y_m = -4.5, value = 999, text = "GM" },
      "not-a-table", { action = "score.set", unknown = 1 },
      { action = "bad action!" }, { action = "score.set", x_m = 101 }, {},
    }) do gm_s:Fire(pl) end
    fake:advance_time(DT)
    same({ 0, score0 }, { #events, latest_snap().snakes[1].score })
    send_cmd(H.gm_message(3, "forged-gm", "score.set", { target_id = eid, value = 999 }), DT)
    local s_forge = assert(HH.find_snake_by_account(latest_snap(), "acc-1"))
    local h0 = s_forge.heading_rad
    same({ 0, score0 }, { #events, s_forge.score })
    send_cmd(H.direction_message(3, -math.sin(h0), math.cos(h0)), SNAP_DT)
    local latest = latest_snap()
    ok_t(latest.type == MSG.SNAPSHOT and assert(HH.find_snake_by_account(latest, "acc-1")).heading_rad ~= h0)

    local min_depth, calls = math.huge, 0
    local function obs() calls, min_depth = calls + 1, math.min(min_depth, fake.task_service.depth) end
    store.on_call = obs
    fake.archive_service.on_get, fake.archive_service.on_set = obs, obs
    fake:remove_player(orig_lp)
    remount(nil, HH.make_account_record(0, Config.REVIVE.PARADISE_COIN_REVIVE_PRICE, nil, 0, 0), true)
    fake:add_player(orig_lp)
    go({ "e", 4 }, { "r" }, { "cmd", H.choose_revive_message(3, "revive-1", Protocol.REVIVE_MODES.PARADISE_COIN), DT })
    ok_t(calls > 0 and fake.task_service.spawn_calls > 0 and min_depth >= 1)
    store.on_call, fake.archive_service.on_get, fake.archive_service.on_set = nil, nil, nil

    fake:remove_player(orig_lp)
    remount(nil, HH.make_account_record(20, 100, nil, 0, 0), true)
    fake:add_player(orig_lp)
    enter_select(6)
    local revives = {}
    fake:remote(CH.REVIVE).OnClientEvent:Connect(function(p) revives[#revives + 1] = assert(Protocol.decode(p)) end)
    local dead = drive_revive()
    ok_t(assert(dead.local_player).account_id == "acc-1" and dead.local_player.revive ~= nil)
    for _, c in ipairs({ { 3, "revive-free-1", false }, { 4, "revive-after-auto", true } }) do
      if c[3] then
        assert.is_not_nil(drive_revive(true))
        eq(1, #revives)
      end
      send_cmd(H.choose_revive_message(c[1], c[2], Protocol.REVIVE_MODES.FREE), DT)
      assert_fields(revives[#revives], {
        type = MSG.REVIVE_RESULT, request_id = c[2], mode = Protocol.REVIVE_MODES.FREE,
        ok = false, reason = Protocol.REJECTION_REASONS.INVALID_STATE,
      })
    end
  end)

  it("摇杆生命周期/限频归零、5 种相机映射、HUD 技能按钮 10 技能原地切换与触控释放", function()
    local _, dirs = mount_joystick(true)
    local vis, fired = {}, false
    go({ "jd", 1, 0 })
    Boot.on_message(function() vis[#vis + 1] = js_enabled() end)
    intercept(engine.camera, function()
      if not fired then
        fired = true
        go({ "s", 2, "revive" }, { "s", 3 })
      end
    end, "Pitch")
    adv()
    same({ { true, true }, { { -1, 0 }, { 0, 0 } }, true }, { vis, dirs, js_enabled() })
    go({ "je" }, { "jd", 1, 0 })
    same({ { -1, 0 }, { 0, 0 }, { -1, 0 } }, dirs)

    _, dirs = mount_joystick(true)
    go({ "jd", 1, 0 }, { "s", 2, "revive", nil, nil, DT * 2 })
    assert.is_false(js_enabled())
    go({ "jm", 0, 1, 1 }, { "s", 3 })
    assert.is_true(js_enabled())
    go({ "js" }, { "jm", 0, 1, 1 }, { "jm", -1, 0, 1 })
    same({ { -1, 0 }, { 0, 0 }, { 0, -1 }, { 1, 0 } }, dirs)

    _, dirs = mount_joystick(false)
    go({ "jd", 1, 0 })
    eq(0, #dirs)
    snap(1)
    assert.is_true(js_enabled())
    go({ "jd", 1, 0 })
    ok_t(Boot.dispose())
    ok_t(Boot.dispose())
    same({ { { -1, 0 }, { 0, 0 } }, false, { 0, 0, 0 } }, { dirs, js_enabled(), js_lcounts() })
    go({ "jm", 0, 1, 1 }, { "je" })
    eq(2, #dirs)
    ok_t(Boot.init(ACC_AUTO))
    same({ false, { 1, 1, 1 } }, { js_enabled(), js_lcounts() })
    go({ "s", 1 }, { "jd", 1, 0 })
    same({ { -1, 0 }, { 0, 0 }, { -1, 0 } }, dirs)

    for _, st in ipairs({ "revive", "left" }) do
      _, dirs = mount_joystick(true)
      go({ "jd", 1, 0 })
      snap(2, st)
      same({ false, { { -1, 0 }, { 0, 0 } } }, { js_enabled(), dirs }, st)
      go({ "a", DT * 2 }, { "jm", -1, 0, 1 }, { "je" }, { "s", 3, st })
      eq(2, #dirs, st)
      go({ "s", 4 }, { "jd", 1, 0 })
      same({ true, { -1, 0 } }, { js_enabled(), dirs[3] }, st)
    end

    for _, c in ipairs({
      { "同拍限频", { { -1, 0 }, { 0, -1 } }, { { -1, 0 }, { 0, -1 }, { 0, 0 } },
        { { "jd", 1, 0 }, { "jm", 0, 1, 1 }, { "jm", -1, 0, 1 }, { "s", 2, "revive" } } },
      { "松手排队", { { -1, 0 }, { 0, -1 } }, { { -1, 0 }, { 0, -1 }, { 0, 0 } }, {
        { "jd", 1, 0 }, { "jm", 0, 1, 1 }, { "je" },
        { "s", 2, "revive" }, { "je" },
      } },
    }) do
      _, dirs = mount_joystick(true)
      go(table.unpack(c[4]))
      same(c[2], dirs, c[1])
      adv()
      same(c[3], dirs, c[1])
      adv()
      eq(#c[3], #dirs, c[1])
    end

    go({ "b", false }, { "hm" })
    local sent, enters = collect_cmds(), 0
    ok_t(Boot.init(AUTO))
    assert_no_custom_js()
    assert_disabled_core_gui()
    same({ false, { 1, 1, 1 } }, { js_enabled(), js_lcounts() })
    for _, m in ipairs(sent) do
      if m.type == MSG.ENTER_ROOM then enters = enters + 1 end
    end
    eq(1, enters)
    snap(1)
    assert.is_true(js_enabled())

    local function last_of(t)
      for i = #sent, 1, -1 do
        if sent[i].type == t then return sent[i] end
      end
    end

    local function dir_count()
      local n = 0
      for i = 1, #sent do
        if sent[i].type == MSG.DIRECTION_INPUT then n = n + 1 end
      end
      return n
    end

    -- 首帧 JoystickStart + JoystickMove(0, 0, 0)、死区内与 NaN/Inf 均不发包。
    go(
      { "js" }, { "jm", 0, 0, 0 }, { "jm", 0.01, 0, 0.01 },
      { "jm", 0 / 0, 0, 1 }, { "jm", 1, math.huge, 1 }, { "jm", 1, 0, 0 / 0 }, { "jm", -math.huge, 0, 1 }
    )
    eq(0, dir_count())

    local rot_cf = { RightVector = { x = 0, y = 0, z = -1 }, LookVector = { x = -0.8, y = -0.6, z = 0 } }
    local bad_cf = { RightVector = { x = math.huge, y = 0, z = 0 }, LookVector = { x = 0, y = -0.8, z = -0.6 } }
    for _, c in ipairs({
      { 1, 0, 1, -1, 0, false }, { 0, 1, 1, 0, -1, true }, { 3, 4, 5, -0.6, -0.8, true },
      { 1, 0, 1, 0, -1, true, rot_cf }, { 0, 1, 1, -1, 0, true, rot_cf }, { 0, 1, 1, 0, -1, true, bad_cf, true },
    }) do
      if c[6] then adv() end
      if c[8] then
        for i = #sent, 1, -1 do sent[i] = nil end
      end
      if c[7] ~= nil then engine.camera.CFrame = c[7] end
      go({ "jm", c[1], c[2], c[3] })
      local dm = assert(last_of(MSG.DIRECTION_INPUT))
      assert_fields(dm, { direction_x = H.near(c[4], 1e-6), direction_y = H.near(c[5], 1e-6) })
    end
    same({ { x = 0, y = 1 }, 1 }, {
      engine.user_input_service:GetJoystickMoveVector(), engine.user_input_service:GetJoystickMoveLength(),
    })
    -- 死区回中、零长度回中与 JoystickEnd 归零及幂等。
    adv()
    go({ "jm", 0.01, 0, 0.01 })
    assert_fields(assert(last_of(MSG.DIRECTION_INPUT)), { direction_x = 0, direction_y = 0 })
    local dc = dir_count()
    adv()
    go({ "jm", 0, 0, 0 })
    eq(dc, dir_count())
    adv()
    engine.camera.CFrame = nil
    go({ "jm", 1, 0, nil })
    assert_fields(assert(last_of(MSG.DIRECTION_INPUT)), { direction_x = H.near(-1, 1e-6), direction_y = H.near(0, 1e-6) })
    adv()
    go({ "jm", 1, 0, 0 })
    assert_fields(assert(last_of(MSG.DIRECTION_INPUT)), { direction_x = 0, direction_y = 0 })
    adv()
    go({ "jm", 1, 0, 1 })
    adv()
    go({ "je" })
    assert_fields(assert(last_of(MSG.DIRECTION_INPUT)), { direction_x = 0, direction_y = 0 })
    same({ { x = 0, y = 0 }, 0 }, {
      engine.user_input_service:GetJoystickMoveVector(), engine.user_input_service:GetJoystickMoveLength(),
    })
    dc = dir_count()
    adv()
    go({ "je" })
    eq(dc, dir_count())

    assert_no_custom_skill_btn()
    assert_disabled_core_gui()
    assert_no_jump_native()
    same({ false, false }, { jump_enabled(), skill_btn_ready() })
    local cast_before = #sent
    click_skill_btn()
    eq(cast_before, #sent)

    local sp = make_snap(2, nil, SKILLS.INK_BOMB, 10)
    sp.pickups, sp.local_player.gold_beans, sp.local_player.paradise_coins = { H.food5_pickup() }, 20, 50
    fake:remote(CH.SNAPSHOT):FireAllClients(assert(enc_env(sp)))
    adv()
    assert_no_jump_native()
    assert_skill_ui(SKILLS.INK_BOMB)
    local skill_node = req("skill_cast_disc")
    assert_fields(skill_node.Color, rgba_t(UiTokens.COLOR.HUD_SKILL_RING))
    skill_btn().OnTouchBegan:Fire(fake.local_player)
    assert_fields(skill_node.Color, rgba_t(UiTokens.COLOR.HUD_SKILL_RING_PRESS))
    skill_btn().OnTouchEnded:Fire(fake.local_player)
    assert_fields(skill_node.Color, rgba_t(UiTokens.COLOR.HUD_SKILL_RING))
    click_skill_btn()
    eq(SKILLS.INK_BOMB, assert(last_of(MSG.CAST_SKILL)).skill)
    -- 不做本地乐观消费：在服务端快照清空 held_skill 前技能按钮保持可见。
    assert_skill_ui(SKILLS.INK_BOMB, true)
    ok_t(#engine.render_units >= 2 and engine.camera.CFrame ~= nil)

    boot(ACC_AUTO)
    assert_no_custom_skill_btn()
    assert_disabled_core_gui()
    assert_no_jump_native()
    same({ false, false }, { jump_enabled(), skill_btn_ready() })
    local casts = collect_cmds(MSG.CAST_SKILL)
    local nodes_before_skill = #engine.nodes
    local jump_writes = 0
    local orig_set_cg, cgt = engine.starter_gui.SetCoreGuiEnabled, _G.Enums.CoreGuiType
    engine.starter_gui.SetCoreGuiEnabled = function(self, gui_type, enabled)
      if gui_type == cgt.JumpButton and enabled == true then jump_writes = jump_writes + 1 end
      return orig_set_cg(self, gui_type, enabled)
    end
    local seq = 10
    for _, c in ipairs({
      { nil, false }, { SKILLS.INK_BOMB, true }, { SKILLS.FIRE_RING, true },
      { SKILLS.MUD_SWAMP, true }, { SKILLS.AUTO_TURRET, true },
      { SKILLS.SCALPEL, true }, { SKILLS.GOLDEN_BELL, true },
      { SKILLS.VACUUM, true }, { SKILLS.SPEED_BOOTS, true },
      { SKILLS.GIANTIZE, true }, { SKILLS.DISGUISE_MINE, true },
      { nil, false },
    }) do
      for i = 1, 3 do
        seq = seq + 1
        snap(seq, nil, c[1], 10, DT)
        same({ c[2], false, 0 }, { skill_btn_ready(), jump_enabled(), jump_writes }, tostring(c[1]) .. i)
        if c[1] ~= nil then
          assert_skill_ui(c[1])
        else
          if #casts > 0 and i == 1 then
            assert.is_true(req("skill_cast_wave").Visible)
            eq("已施放", req("skill_cast_caption").Text)
            adv(0.4)
          end
          assert.is_false(req("skill_cast_wave").Visible)
          same({ false, false }, { req("skill_cast_icon").Visible, req("skill_cast_caption").Visible })
        end
        eq(nodes_before_skill, #engine.nodes, tostring(c[1]) .. i)
      end
      local before_c = #casts
      click_skill_btn()
      if c[1] ~= nil then
        eq(before_c + 1, #casts, tostring(c[1]))
        eq(c[1], casts[#casts].skill)
        assert_skill_ui(c[1], true)
      else
        eq(before_c, #casts, "no_skill")
        assert.is_false(skill_btn_ready(), "no_skill")
      end
      adv(DT * 10)
    end
    engine.starter_gui.SetCoreGuiEnabled = orig_set_cg
    same({ false, 0 }, { jump_enabled(), jump_writes })
  end)

  it("选色设置换手后预览与引导恢复，商城和榜单互斥且不误入场", function()
    boot(ACC_AUTO, { host = true })
    fake:advance_time(SNAP_DT)
    local selects, buys = collect_cmds(MSG.SELECT_COLOR), collect_cmds(MSG.PURCHASE_REQUEST)
    local created, tint = #engine.nodes, req("color_preview_5").Color
    expect_ui({ "color_btn_settings", VT_ON, "btn_settings", false, "color_open_shop_button", VT_ON })
    click("color_btn_settings")
    expect_ui({ "color_pref_hand", VT_ON, "color_preview_5", false, "color_1_card", false,
      "color_open_shop_button", false, "right_joystick", false })
    click("color_pref_hand")
    click("color_pref_size")
    assert.is_false(js_enabled())
    expect_ui({ "color_pref_hand_text", "左手技能", "right_joystick", false })
    click("color_btn_settings")
    expect_ui({ "color_hint", "右手转向，左手放道具", "color_preview_5", { Visible = true, Color = tint } })
    click("color_open_shop_button", false, DT)
    expect_ui({ "revive_shop_card", true, "color_btn_settings", false, "btn_toggle_leaderboard", false })
    click("revive_shop_back_button", false, DT)
    click("color_btn_settings")
    click("btn_toggle_leaderboard", false, DT)
    expect_ui({ "leaderboard_title", true, "color_btn_settings", false, "color_pref_hand", false })
    click("leaderboard_close", false, DT)
    expect_ui({ "color_btn_settings", VT_ON, "color_preview_5", { Visible = true, Color = tint },
      "color_pref_hand", false, "color_open_shop_button", VT_ON })
    eq(0, #selects)
    eq(0, #buys)
    eq(created, #engine.nodes)
    click("color_1_card", false, "snap")
    eq(1, #selects)
    expect_ui({ "color_btn_settings", false, "btn_settings", VT_ON, "right_joystick", VT_ON })
    click("btn_settings")
    expect_ui({ "pref_hand_text", "左手技能", "pref_size_text", "技能键：大号" })
  end)

  it("同账号重新开局与商城返回均恢复上次实际入场的高亮和蛇体预览", function()
    boot(ACC_AUTO, { host = true })
    click("color_10_card", false, "snap")
    eq(10, H.find_snake(latest_snap(), "acc-1").color_index)
    Boot.dispose()
    fake:remove_player(fake.local_player)
    fake:add_player(fake.local_player)
    boot(ACC_AUTO)
    fake:advance_time(SNAP_DT)
    local selects = collect_cmds(MSG.SELECT_COLOR)
    local created = #engine.nodes
    for _ = 1, 3 do
      expect_ui({
        "color_modal_mask", true, "color_10_card", { Color = rgba_t(UiTokens.COLOR.CARD_SELECTED), TouchEnabled = true },
        "color_1_card", { Color = rgba_t(UiTokens.COLOR.CARD_CREAM) },
        "color_preview_1", { Visible = true, Color = rgba_t({ 181, 23, 158 }) },
        "color_preview_5", { Visible = true, Color = rgba_t({ 181, 23, 158 }) },
      })
      click("color_open_shop_button", false, "snap")
      expect_ui({ "color_preview_5", false, "revive_shop_card", true })
      click("revive_shop_back_button", false, DT)
      eq(created, #engine.nodes)
      eq(0, #selects)
    end
    click("color_10_card", false, "snap")
    eq(1, #selects)
    eq(10, H.find_snake(latest_snap(), "acc-1").color_index)
  end)

  it("预购未付先入场，战斗中迟到回执不重开商城，下一次复活使用新等级", function()
    boot(ACC_AUTO, { host = true, gm_mount = true })
    fake:advance_time(SNAP_DT)
    click("color_open_shop_button", false, DT)
    click("revive_shop_SIZE_button", false, DT)
    click("revive_shop_back_button", false, DT)
    click("color_3_card", false, "snap")
    eq(0, H.find_snake(latest_snap(), "acc-1").attributes.size_tier)
    local commerce = fake.commodity_service
    eq(1, #commerce.prompt_calls)
    for _ = 1, 2 do commerce:complete_purchase(commerce.prompt_calls[1].raw_goods_id, 1, fake.local_player) end
    fake:advance_time(SNAP_DT)
    expect_ui({ "hud_card_bg", true, "revive_modal_mask", false, "color_modal_mask", false })
    eq(1, latest_snap().local_player.upgrades.SIZE)
    eq(0, H.find_snake(latest_snap(), "acc-1").attributes.size_tier)
    drive_revive(false)
    adv(0.4)
    click("revive_open_shop_button", false, DT)
    expect_ui({
      "revive_shop_countdown_value", true, "revive_shop_SIZE_level", "1/30",
      "revive_shop_SIZE_button", { TouchEnabled = true },
    })
    eq(1, H.find_snake(drive_revive(true), "acc-1").attributes.size_tier)
    expect_ui({ "hud_card_bg", true, "revive_modal_mask", false })
  end)

  it("选色往返永久强化不入场，满级禁购、待付跨页保留，到账后点击选色出生", function()
    fake:account_store().data["acc-1"] = HH.make_account_record(0, 0, { SPEED = 30 })
    boot(AUTO, { host = true })
    local selects, buys = collect_cmds(MSG.SELECT_COLOR), collect_cmds(MSG.PURCHASE_REQUEST)
    local created = #engine.nodes
    fake:advance_time(SNAP_DT)
    click("btn_toggle_leaderboard", false, DT)
    expect_ui({ "leaderboard_title", true, "color_open_shop_button", false, "revive_shop_card", false })
    click("leaderboard_close", false, DT)
    local function open_shop()
      expect_ui({ "color_modal_mask", true, "color_open_shop_button", { TouchEnabled = true } })
      click("color_open_shop_button", false, "snap")
      expect_ui({
        "color_modal_mask", false, "revive_shop_card", true, "revive_countdown_card", false,
        "revive_summary_card", false, "revive_auto_hint", false,
        "btn_toggle_leaderboard", false, "leaderboard_title", false,
        "revive_shop_countdown_caption", false, "revive_shop_countdown_value", false,
        "revive_shop_SPEED_button_text", "已满级", "revive_shop_SPEED_button", { TouchEnabled = false },
      })
    end
    open_shop()
    click("revive_shop_SPEED_button")
    click("revive_shop_SNAKE_BODY_button", false, DT)
    click("revive_shop_back_button", false, DT)
    expect_ui({ "revive_modal_mask", false, "color_modal_mask", true })
    open_shop()
    expect_ui({ "revive_shop_SNAKE_BODY_button_text", "待确认", "revive_shop_SNAKE_BODY_button", { TouchEnabled = false } })
    click("revive_shop_SNAKE_BODY_button")
    eq(1, #buys)
    eq(0, #selects)
    local commerce = fake.commodity_service
    eq(1, #commerce.prompt_calls)
    commerce:complete_purchase(commerce.prompt_calls[1].raw_goods_id, 1, fake.local_player)
    adv()
    expect_ui({ "revive_shop_SNAKE_BODY_level", "1/99", "revive_shop_card", true })
    click("revive_shop_back_button", false, DT)
    expect_ui({ "color_10_card", { TouchEnabled = true, SwallowTouchEnabled = true } })
    click("color_10_card", false, "snap")
    eq(1, #selects)
    assert_fields(H.find_snake(latest_snap(), "acc-1"), { color_index = 10, score = 20 })
    expect_ui({ "color_modal_mask", false, "revive_modal_mask", false, "hud_card_bg", true })
    eq(created, #engine.nodes)
  end)

  it("EUI 左下原点/九宫格、4 档视口重排、按钮流/#101、五态互斥与手动榜单", function()
    boot()
    assert.is_not_nil(Boot.create_hud())
    local first, frame = engine.nodes[1], UiLayout.new_frame()
    ok_t(UiLayout.compute_into(1280, 720, frame))
    assert_fields(frame.hud_card, { x = 100, y = 136, w = 232, h = 60 })
    assert_fields(first, { unit_type = "EUIImage", Anchor = { x = 0, y = 0 } })
    rect(first, frame.hud_card, 720, "HUD 底板")
    assert.is_not_nil(Boot.create_color_panel())
    expect_ui({ "color_1_swatch", { Color = rgba_t({ 230, 57, 70 }) }, "color_1_button", { TouchEnabled = true } })
    for _, n in ipairs(engine.nodes) do
      if n.Anchor ~= nil then same({ x = 0, y = 0 }, n.Anchor, n.Name) end
      if n.StretchArea ~= nil then
        assert.is_false(n.StretchAreaPercentEnabled, n.Name)
        ok_t(n.StretchArea.x + n.StretchArea.y <= math.floor(n.Size.y * 0.8), n.Name)
        ok_t(n.StretchArea.z + n.StretchArea.w <= math.floor(n.Size.x * 0.8), n.Name)
      end
    end
    local hud_card = req("hud_card_bg")
    local m = math.min(UiTokens.STRETCH.HUD_CARD.top, math.floor(hud_card.Size.y * 0.4))
    assert_fields(hud_card.StretchArea, { x = m, y = m })

    boot(ACC_AUTO, { res = { x = 0, y = 0 } })
    assert_no_custom_js()
    assert_no_custom_skill_btn()
    local init_n, vf = #engine.nodes, UiLayout.new_frame()
    local rects = {
      "btn_toggle_leaderboard", "leaderboard_toggle", "skill_cast_button", "skill_button",
      "hud_card_bg", "hud_card", "hud_status_bg", "hud_status",
      "combat_banner_bg", "combat_banner",
    }
    local inside = {
      "stat_score_caption", "hud_card_bg", "revive_countdown_caption", "revive_modal_bg",
      "color_1_button", "color_modal_bg", "color_4_button", "color_modal_bg",
      "leaderboard_tab_kills", "leaderboard_modal_bg", "leaderboard_tab_revives", "leaderboard_modal_bg",
      "skill_cast_icon", "skill_cast_button", "skill_cast_caption", "skill_cast_badge",
    }
    for _, vp in ipairs({
      { 1280, 720, false, 16 }, { 1920, 1080, false, 24 }, { 720, 1280, true, 16 }, { 960, 540, false, 16 },
      { 800, 480, false, 16 }, { 2400, 1080, false, 24 }, { 1920, 1441, false, 24 }, { 1280, 720, false, 16 },
    }) do
      local sw, sh, portrait, font = vp[1], vp[2], vp[3], vp[4]
      engine.resolution.x, engine.resolution.y = sw, sh
      adv(DT, 30)
      eq(init_n, #engine.nodes)
      ok_t(UiLayout.compute_into(sw, sh, vf))
      ok_t(vf.scale >= UiLayout.MIN_SCALE and vf.scale <= UiLayout.MAX_SCALE and vf.is_portrait == portrait)
      for i = 1, #rects, 2 do rect(engine:find(rects[i]), vf[rects[i + 1]], sh, rects[i]) end
      local cap = req("stat_score_caption")
      ok_t(cap.FontSize == font and req("revive_countdown_caption").FontSize >= UiLayout.MIN_FONT_SIZE)
      ok_t(math.abs(rect(cap).x - (vf.hud_card.x + vf.hud_pad)) <= 0.51)
      for i = 1, #inside, 2 do
        local a, b = rect(req(inside[i])), rect(req(inside[i + 1]))
        ok_t(a.x >= b.x - 0.51 and a.y >= b.y - 0.51, inside[i])
        ok_t(a.x + a.w <= b.x + b.w + 0.51 and a.y + a.h <= b.y + b.h + 0.51, inside[i])
      end
      if sw == 960 and sh == 540 then
        for _, name in ipairs({
          "revive_feedback_text", "revive_mode_paradise_coin_card", "revive_mode_keep_revive_card", "revive_shop_card",
        }) do
          local r = rect(req(name))
          ok_t(r.y >= vf.bottom_margin - 0.51, name .. " 960x540 复活内容越过底部安全线")
        end
      end
      for _, pair in ipairs({
        { "color_1_button", "color_4_button" }, { "leaderboard_tab_kills", "leaderboard_tab_revives" },
      }) do
        local r1, r2 = rect(req(pair[1])), rect(req(pair[2]))
        if portrait and pair[1] == "color_1_button" then
          ok_t(math.abs(r1.x - r2.x) <= 0.51 and r2.y < r1.y)
        else
          ok_t(math.abs(r1.y - r2.y) <= 0.51 and r2.x > r1.x)
        end
      end
    end

    fake:account_store().data["acc-1"] = HH.make_account_record(50, 100, nil, 0, 0)
    fake.commodity_service.auto_complete = true
    boot(AUTO, { host = true, gm_mount = true })
    assert_no_custom_js()
    assert_no_custom_skill_btn()
    assert_disabled_core_gui()
    local n_init = #engine.nodes
    same({ false, false }, { js_enabled(), jump_enabled() })
    go(
      { "u", { "leaderboard_title", false, "hud_card_bg", false, "hud_status_bg", false } },
      { "c", "color_3_button", false, "snap" }
    )
    eq(n_init, #engine.nodes)
    same({ true, false }, { js_enabled(), jump_enabled() })
    go(
      { "u", { "color_title", false, "stat_score_caption", true, "leaderboard_title", false,
        "btn_toggle_leaderboard", true, "hud_card_bg", true,
        "hud_status_bg", true,
        "status_protection_name", true, "status_protection_time", true } },
      { "c", "btn_toggle_leaderboard", false, DT }, { "u", { "leaderboard_title", true } },
      { "r" }, { "a", 0.36 },
      { "u", { "revive_countdown_caption", true, "leaderboard_title", false,
        "btn_toggle_leaderboard", false, "revive_shop_SNAKE_BODY_button", { TouchEnabled = false } } },
      { "c", "revive_open_shop_button", false, DT },
      { "u", { "revive_shop_SNAKE_BODY_button", { TouchEnabled = true } } },
      { "c", "revive_shop_SNAKE_BODY_button", false, "snap" },
      { "c", "revive_shop_back_button", false, DT },
      { "u", { "revive_shop_SNAKE_BODY_level", "1/99", "revive_gold_beans_value", H.NIL,
        "revive_mode_paradise_coin_button", { TouchEnabled = true } } },
      { "c", "revive_mode_paradise_coin_button", false, "snap" },
      { "u", { "revive_countdown_caption", false } }
    )
    ok_t(Host.refresh_leaderboard(Protocol.LEADERBOARD_BOARDS.REVIVES))
    go(
      { "c", "btn_toggle_leaderboard" }, { "c", "leaderboard_tab_revives" },
      { "u", { "leaderboard_row_1_value", "1", "leaderboard_self_value", "1" } }, { "hd" }, { "rem", fake.local_player }
    )

    local max_up = {
      SNAKE_BODY = Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS,
      SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0,
    }
    fake:account_store().data["acc-1"] = HH.make_account_record(50, 100, max_up, 0, 0)
    boot(AUTO, { host = true, gm_mount = true })
    local purchases = collect_cmds(MSG.PURCHASE_REQUEST)
    go(
      { "e", 6 }, { "r" }, { "a", 0.36 }, { "c", "revive_open_shop_button", false, DT },
      { "u", { "revive_shop_card", true } },
      { "u", { "revive_shop_SNAKE_BODY_button", { TouchEnabled = false }, "revive_shop_SNAKE_BODY_level", "99/99" } },
      { "c", "revive_shop_SNAKE_BODY_button" }, { "t", DT }
    )
    eq(0, #purchases)

    boot(ACC_AUTO, { gm = true })
    assert_no_custom_js()
    assert_no_custom_skill_btn()
    assert_disabled_core_gui()
    local modals = { "color_modal_mask", "revive_modal_mask", "hud_card_bg", "leaderboard_modal_mask", "gm_drawer" }
    local sent, nodes = collect_cmds(), #engine.nodes

    local function assert_mode(expected, expect_skill)
      for i, name in ipairs(modals) do eq(i == expected, req(name).Visible, name) end
      eq(expected == 3, js_enabled(), "CoreGuiType.Joystick")
      assert.is_false(jump_enabled(), "CoreGuiType.JumpButton 永久禁用")
      eq(expected == 3 and expect_skill == true, skill_btn_ready(), "skill_cast_button")
      if expected ~= 3 then
        local n0 = #sent
        go({ "jd", 1, 0 })
        click_skill_btn()
        eq(n0, #sent)
      end
    end

    assert_mode(1, false)
    for _, step in ipairs({
      { 3, true, { "s", 1, nil, SKILLS.INK_BOMB } }, { 5, false, { "c", "gm_toggle" } },
      { 3, true, { "c", "btn_toggle_leaderboard" } }, { 3, true, { "c", "gm_toggle" } },
      { 2, false, { "s", 2, "revive" } }, { 2, false, { "c", "btn_toggle_leaderboard" } },
      { 3, true, { "s", 3, nil, SKILLS.INK_BOMB } },
      { 5, false, { "c", "gm_toggle" } }, { 3, true, { "c", "gm_collapse" } },
      { 3, true, { "c", "btn_toggle_leaderboard" } }, { 3, true, { "c", "leaderboard_close" } },
    }) do
      go(step[3])
      assert_mode(step[1], step[2])
    end
    eq(nodes, #engine.nodes)

    -- 持有技能切回 HUD 后点击右下技能按钮仍正常释放。
    local casts_all = collect_cmds(MSG.CAST_SKILL)
    click_skill_btn()
    eq(1, #casts_all)
    eq(SKILLS.INK_BOMB, casts_all[1].skill)
    assert_skill_ui(SKILLS.INK_BOMB, true)
    assert.is_false(jump_enabled())

    go({ "c", "gm_toggle" }, { "u", { "gm_drawer", true } })
    for _, blk in ipairs({
      { "gm_drawer", "leaderboard_modal_bg", { "c", "btn_toggle_leaderboard" } },
      { "leaderboard_modal_bg", "revive_modal_mask", { "s", 4, "revive" } },
    }) do
      local fh = fail_on(req(blk[1]), "Visible", "hide")
      go(blk[3], { "u", { blk[1], true, blk[2], false } })
      fh.allow()
      go({ "a", 1 / 60 }, { "u", { blk[1], false, blk[2], true } })
    end

    -- dispose 隐藏技能按钮并断开 OnClicked/InputBegan 监听，销毁后再触发无副作用。
    boot(ACC_AUTO)
    local after_dispose_casts = collect_cmds(MSG.CAST_SKILL)
    snap(1, nil, SKILLS.FIRE_RING)
    assert_no_jump_native()
    assert_skill_ui(SKILLS.FIRE_RING)
    local btn_after = skill_btn()
    ok_t(Boot.dispose())
    same({ false, 0, 0 }, { jump_enabled(), jump_lcount(), btn_after.OnClicked:listener_count() })
    click_skill_btn()
    eq(0, #after_dispose_casts)

    boot(ACC_AUTO)
    local auto_mask, count = req("leaderboard_modal_mask"), #engine.nodes
    local manual = assert(Boot.create_leaderboard_panel(engine.root))
    local manual_mask = engine.nodes[count + 1]
    assert_fields(manual_mask, { Name = "leaderboard_modal_mask", Visible = false })
    go({ "s", 1 }, { "c", "btn_toggle_leaderboard" }, { "p", 1, "kills", 2, 17 })
    same({ false, "17", 17, false }, {
      auto_mask.Visible, req("leaderboard_row_1_value").Text,
      manual:view().boards_by_id.kills.entries[1].value, manual_mask.Visible,
    })
    go(
      { "c", "leaderboard_close" }, { "m", manual, "set_visible", true },
      { "u", { manual_mask, true, auto_mask, false } }, { "s", 2 },
      { "u", { manual_mask, true, auto_mask, false } }
    )
    ok_t(Boot.dispose())
    for _, n in ipairs(engine.nodes) do ok_t(n.removed_from_parent) end
    manual:set_visible(false)
    ok_t(manual:view().visible)
  end)

  it("五面板自动挂载后 600 个 60 Hz 零脏帧累计堆增长不超过半 KB", function()
    boot(ACC_AUTO, { gm = true })
    local count, accepted = #engine.nodes, 0
    expect_ui({ "color_modal_mask", true })
    assert(Boot.on_message(function(m)
      if m.type == MSG.SNAPSHOT then accepted = accepted + 1 end
    end))
    for i = 1, 30 do
      snap(i, nil, nil, i, nil, 7, 9)
      adv(1 / 60, 6)
    end
    same({ 30, "30" }, { accepted, req("stat_score_value").Text })
    go(
      { "c", "gm_toggle" }, { "c", "gm_tab_body" }, { "u", { "gm_page_body", true, "gm_body_score_value", "30" } },
      { "c", "btn_toggle_leaderboard" }, { "p", 1, "kills", 1, 11 },
      { "u", { "leaderboard_row_1_value", { Visible = true, Text = "11" } } },
      { "s", 31, "revive", nil, nil, nil, 7, 9 }, { "u", { "revive_modal_mask", true } },
      { "s", 32, nil, nil, 42, nil, 7, 9 }, { "u", { "stat_score_value", { Visible = true, Text = "42" } } }
    )
    same({ 32, count }, { accepted, #engine.nodes })

    local cam_w = fail_on(engine.camera, "Pitch", "count")
    adv(1 / 60, 600)
    local b_frames = cam_w.n
    local growth_kb = measure_gc_kb(adv, 1 / 60, 600)
    same({ b_frames + 600, 32, count, "42" }, { cam_w.n, accepted, #engine.nodes, req("stat_score_value").Text })
    ok_t(#engine.render_units > 0)
    ok_t(growth_kb <= 0.5, string.format("600 个零脏帧累计新增堆 %.3f KB", growth_kb))
  end)

  it("真实 10 Hz 快照在帧出口被接受并按需冲刷且面板零冗余写入", function()
    local accepted, checked_acc, checked_exits = 0, 0, 0
    local obs = observe_flushes(function()
      if accepted > checked_acc then checked_acc, checked_exits = accepted, checked_exits + 1 end
    end)
    boot(ACC_AUTO, { gm = true })
    obs.stop()
    local frame, wire_idx, in_frame, in_cam = 0, 0, 0, false
    assert(Boot.on_message(function(m)
      if m.type == MSG.SNAPSHOT then
        accepted = accepted + 1
        if in_cam then in_frame = in_frame + 1 end
      end
    end))
    local snap_n, warm_n, wires, ui_writes = 100, 10, {}, 0
    local remote, get_service = fake:remote(CH.SNAPSHOT).OnClientEvent, _G.game.GetService
    _G.World.CurrentCamera = nil
    local r_gs = patch(_G.game, "GetService", function(self, name)
      if name == "World" and #wires > 0 then
        frame = frame + 1
        if frame % 6 == 0 then
          wire_idx, in_cam = wire_idx + 1, true
          remote:Fire(wires[wire_idx])
          in_cam = false
        end
      end
      return get_service(self, name)
    end)
    local col, decode = count_color_new(), Protocol.decode
    local cd_node, cd_text_writes, cd_29_writes, cd_30_writes, other_ui_writes =
      req("revive_countdown_value"), 0, 0, 0, 0

    local function bump_cd(field, val)
      ui_writes = ui_writes + 1
      if field == "Text" then
        cd_text_writes = cd_text_writes + 1
        if val == "2.9s" then
          cd_29_writes = cd_29_writes + 1
        elseif val == "3.0s" then
          cd_30_writes = cd_30_writes + 1
        end
      else
        other_ui_writes = other_ui_writes + 1
      end
    end

    local function bump_other()
      ui_writes = ui_writes + 1
      other_ui_writes = other_ui_writes + 1
    end

    for _, n in ipairs(engine.nodes) do intercept(n, n == cd_node and bump_cd or bump_other) end

    local measure_modes = {
      stable = { state = nil, exp_flush = 0, exp_writes = 0, exp_29 = 0, exp_30 = 0, budget_kb = 0.5 },
      revive_same = {
        state = "revive", exp_flush = 0, exp_writes = 0, exp_29 = 0, exp_30 = 0, budget_kb = 0.5,
        ticks = function(i) return 89 - i % 2 end,
      },
      revive_change = {
        state = "revive", exp_flush = snap_n, exp_writes = snap_n,
        exp_29 = snap_n / 2, exp_30 = snap_n / 2, budget_kb = 50,
        ticks = function(i) return 90 - (i % 2) * 3 end,
      },
    }

    local function measure(mode, seq0)
      local spec = assert(measure_modes[mode], "未知 10 Hz 测量模式: " .. tostring(mode))
      frame, wire_idx = 0, 0
      for i = 1, snap_n + warm_n do
        local sp = make_snap(seq0 + i, spec.state, nil, 42, 7, 9)
        if spec.ticks ~= nil then sp.local_player.revive.remaining_ticks = spec.ticks(i) end
        wires[i] = assert(enc_env(sp))
      end
      adv(1 / 60, warm_n * 6)
      local b_acc, b_exit, b_flush = accepted, checked_exits, obs.flushes
      local b_ui, b_cd, b_29, b_30, b_other = ui_writes, cd_text_writes, cd_29_writes, cd_30_writes, other_ui_writes
      local b_col, b_nodes, b_ren, dec_kb = col.calls, #engine.nodes, #engine.render_units, 0
      Protocol.decode = function(wire)
        local b = collectgarbage("count")
        local msg, e = decode(wire)
        dec_kb = dec_kb + (collectgarbage("count") - b)
        return msg, e
      end
      local total_kb = measure_gc_kb(adv, 1 / 60, snap_n * 6)
      Protocol.decode = decode
      same(
        { snap_n, snap_n, spec.exp_flush, (seq0 + snap_n + warm_n) * SNAP_TICKS, 0 },
        { accepted - b_acc, checked_exits - b_exit, obs.flushes - b_flush, Boot.view().latest_tick, in_frame },
        mode
      )
      same(
        { spec.exp_writes, spec.exp_writes, spec.exp_29, spec.exp_30, 0, b_col, b_nodes, b_ren },
        { ui_writes - b_ui, cd_text_writes - b_cd, cd_29_writes - b_29, cd_30_writes - b_30,
          other_ui_writes - b_other, col.calls, #engine.nodes, #engine.render_units },
        mode
      )
      local residual = total_kb - dec_kb
      ok_t(residual <= spec.budget_kb, string.format(
        "%s: 总 %.3f / 解码 %.3f / 剩 %.3f KB（预算 %.1f KB）", mode, total_kb, dec_kb, residual, spec.budget_kb
      ))
      return string.format("%.3f / %.3f / %.3f", total_kb, dec_kb, residual)
    end

    snap(1, nil, nil, 42, nil, 7, 9)
    local stable = measure("stable", 1)
    expect_ui({ "stat_score_value", "42", "gm_body_score_value", "42" })
    local rev_start = 2 + snap_n + warm_n
    snap(rev_start, "revive", nil, nil, nil, 7, 9)
    local revive_same = measure("revive_same", rev_start)
    eq(89, Boot.view().local_player.revive.remaining_ticks)
    expect_ui({ "revive_countdown_value", { Visible = true, Text = "3.0s" } })
    local rev_change_start = rev_start + snap_n + warm_n
    local revive_change = measure("revive_change", rev_change_start)
    eq(90, Boot.view().local_player.revive.remaining_ticks)
    expect_ui({ "revive_countdown_value", { Visible = true, Text = "3.0s" } })
    col.restore()
    r_gs()

    local summary_path = os.getenv("GITHUB_STEP_SUMMARY")
    if summary_path ~= nil then
      local summary = assert(io.open(summary_path, "a"))
      summary:write(
        "\n10 Hz 堆增长 KB（总量 / 协议解码 / 其余）\n\n- 标量不变：", stable,
        "\n- 复活同文案稳态：", revive_same,
        "\n- 复活真实文案变化：", revive_change, "\n"
      )
      summary:close()
    end
  end)

  it("自绘技能按钮启用与榜单触摸首次拒写后在下一帧恢复，同值快照不重复写入", function()
    boot(ACC_AUTO)
    local toggle = req("btn_toggle_leaderboard")
    click("btn_toggle_leaderboard")
    expect_ui({ "leaderboard_modal_mask", true, "color_modal_mask", false })
    local btn = skill_btn()
    local touch = fail_on(btn, "TouchEnabled", "once")
    local board_touch = fail_on(toggle, "TouchEnabled", "once")
    snap(1, nil, SKILLS.INK_BOMB)
    same({ false, false, 1, 1 }, { btn.TouchEnabled == true, toggle.TouchEnabled, touch.n, board_touch.n })
    adv()
    same({ true, true, 2, 2 }, { btn.TouchEnabled == true, toggle.TouchEnabled, touch.n, board_touch.n })
    snap(2, nil, SKILLS.INK_BOMB)
    same({ true, true, 2, 2 }, { btn.TouchEnabled == true, toggle.TouchEnabled, touch.n, board_touch.n })
    touch.allow()
    board_touch.allow()
  end)

  it("拾取技能只更新右下技能按钮与图标名称，榜单按钮和标签不重复写入", function()
    boot(ACC_AUTO)
    snap(1)
    assert_no_jump_native()
    assert.is_false(skill_btn_ready())
    local writes = {}
    local function record(field) writes[#writes + 1] = field end
    intercept(req("btn_toggle_leaderboard"), record)
    intercept(req("btn_toggle_leaderboard_text"), record)
    snap(2, nil, SKILLS.INK_BOMB)
    assert_no_jump_native()
    assert_skill_ui(SKILLS.INK_BOMB)
    expect_ui({ "btn_toggle_leaderboard", VT_ON })
    same({}, writes)
    click("btn_toggle_leaderboard")
    assert_no_jump_native()
    assert.is_true(skill_btn_ready())
    expect_ui({ "leaderboard_close", true, "btn_toggle_leaderboard", false })
    for _, field in ipairs(writes) do assert.are_not.equal("Text", field) end
  end)

  it("技能道具三处共用原色图与职能角标", function()
    boot(ACC_AUTO)
    local attack, trap, defense, boost = { 255, 99, 54 }, { 186, 116, 255 }, { 255, 214, 70 }, { 42, 224, 183 }
    local colors = {
      InkBomb = attack, FireRing = attack, Scalpel = attack,
      DisguiseMine = trap, MudSwamp = trap, AutoTurret = trap, GoldenBell = defense,
      SpeedBoots = boost, Giantize = boost, Vacuum = boost,
    }
    local scene, world, hud = req("skill_scene_1"), req("skill_scene_1_icon"), req("skill_cast_icon")
    local hud_btn, hud_clip = req("skill_cast_button"), req("skill_cast_icon_clip")
    eq(0.5, scene.Anchor.x)
    eq(0, scene.Anchor.y)
    ok_t(scene.Size.x > 0 and scene.Size.x == scene.Size.y)
    local count, casts = #engine.nodes, collect_cmds(MSG.CAST_SKILL)
    local function check_icon(node, skill, mark_parent, origin)
      local parent = mark_parent or node
      local ox, oy = origin and origin.x or 0, origin and origin.y or 0
      local prefix = node.Name .. "_mark_"
      eq(SKILL_UI[skill][2], node.Image, skill)
      eq(node.Size.x, node.Size.y)
      ok_t(node.Visible and node.Size.x > 0 and not node.TouchEnabled)
      same(rgba_t({ 255, 255, 255 }), node.Color)
      local badge = req(prefix .. "1")
      eq("official://image/11018", badge.Image)
      same(rgba_t(colors[skill]), badge.Color, skill)
      local strokes = {}
      for _, layer in ipairs(engine.nodes) do
        if layer.Parent == parent and layer.Visible and string.sub(layer.Name, 1, #prefix) == prefix then
          local size, rx, ry = node.Size.x, layer.Position.x - ox, layer.Position.y - oy
          ok_t(not layer.TouchEnabled and layer.Size.x > 0 and layer.Size.y > 0)
          ok_t(rx >= 0 and rx + layer.Size.x <= size)
          ok_t(ry >= 0 and ry + layer.Size.y <= size)
          strokes[#strokes + 1] = string.format("%s:%.3f:%.3f:%.3f:%.3f", layer.Image,
            rx / size, ry / size, layer.Size.x / size, layer.Size.y / size)
        end
      end
      ok_t(badge.Visible and badge.Parent == parent and #strokes >= 3)
      return table.concat(strokes, ";")
    end
    eq("EUISceneNode", scene.unit_type)
    eq(scene, world.Parent)
    eq(hud_btn, hud_clip.Parent)
    eq(hud_clip, hud.Parent)
    local specs, seen = require("tests.support.skill_ui_expectations").list, {}
    for index, spec in ipairs(specs) do
      local seq, skill = index * 4, spec.id
      local message = make_snap(seq)
      message.pickups = {
        { entity_id = 80 + index, pickup_kind = skill, pool = Protocol.PICKUP_POOLS.NATURAL, x_m = 4, y_m = 2 },
      }
      fake:remote(CH.SNAPSHOT):FireAllClients(assert(enc_env(message)))
      adv(SNAP_DT)
      same({ true, 4, 2, false }, { scene.Visible, scene.Position.x, scene.Position.z, hud.Visible }, skill)
      local shape = check_icon(world, skill)
      assert.is_nil(seen[shape], skill .. " 与其他技能轮廓相同")
      seen[shape] = skill
      snap(seq + 1, nil, skill, nil, SNAP_DT)
      same({ true, 0, 0 }, { scene.Visible, scene.Position.x, scene.Position.z })
      ok_t(scene.Position.y > 1)
      assert_skill_ui(skill)
      eq(shape, check_icon(world, skill))
      eq(shape, check_icon(hud, skill, hud_btn, hud_clip.Position))
      local replacement = specs[index % #specs + 1].id
      snap(seq + 2, nil, replacement, nil, SNAP_DT)
      assert_skill_ui(replacement)
      eq(check_icon(hud, replacement, hud_btn, hud_clip.Position), check_icon(world, replacement))
      click_skill_btn()
      eq(replacement, casts[index].skill)
      ok_t(scene.Visible and hud.Visible)
      local cleared = make_snap(seq + 3)
      if replacement == SKILLS.DISGUISE_MINE then cleared.placed = { H.disguise_mine() } end
      fake:remote(CH.SNAPSHOT):FireAllClients(assert(enc_env(cleared)))
      adv(SNAP_DT)
      same({ false, false, "", count }, { scene.Visible, hud.Visible, hud.Image, #engine.nodes }, replacement)
    end
    Boot.dispose()
    for _, node in ipairs(engine.nodes) do ok_t(node.removed_from_parent, node.Name) end
  end)

  it("启动预建场景技能图标池，战斗运行期池满安全降级且不新建 EUI 节点", function()
    boot(ACC_AUTO)
    local scenes = {}
    for _, node in ipairs(engine.nodes) do
      if type(node.Name) == "string" and node.Name:match("^skill_scene_%d+$") then
        scenes[#scenes + 1] = node
      end
    end
    ok_t(#scenes > 1 and #scenes <= 64, "启动应预建一个有界场景图标池")
    local function visible_scenes()
      local count = 0
      for _, node in ipairs(scenes) do
        if node.Visible then count = count + 1 end
      end
      return count
    end
    local base = #engine.nodes
    local kinds = {
      SKILLS.INK_BOMB, SKILLS.FIRE_RING, SKILLS.MUD_SWAMP, SKILLS.AUTO_TURRET, SKILLS.SCALPEL,
      SKILLS.GOLDEN_BELL, SKILLS.VACUUM, SKILLS.SPEED_BOOTS, SKILLS.GIANTIZE, SKILLS.DISGUISE_MINE,
    }
    local message = make_snap(1)
    message.pickups = {}
    for i = 1, #scenes + 4 do
      message.pickups[i] = {
        entity_id = 100 + i, pickup_kind = kinds[(i - 1) % #kinds + 1],
        pool = Protocol.PICKUP_POOLS.NATURAL, x_m = (i % 6) * 2 - 5, y_m = math.floor((i - 1) / 6) * 2 - 3,
      }
    end
    fake:remote(CH.SNAPSHOT):FireAllClients(assert(enc_env(message)))
    adv(SNAP_DT)
    same({ base, #scenes }, { #engine.nodes, visible_scenes() })
    local cleared = make_snap(2)
    cleared.pickups = {}
    fake:remote(CH.SNAPSHOT):FireAllClients(assert(enc_env(cleared)))
    adv(SNAP_DT)
    same({ base, 0 }, { #engine.nodes, visible_scenes() })
    local reused = make_snap(3)
    reused.pickups = { {
      entity_id = 301, pickup_kind = SKILLS.FIRE_RING,
      pool = Protocol.PICKUP_POOLS.NATURAL, x_m = 1, y_m = 2,
    } }
    fake:remote(CH.SNAPSHOT):FireAllClients(assert(enc_env(reused)))
    adv(SNAP_DT)
    local shown = nil
    for _, node in ipairs(scenes) do
      if node.Visible then shown = node end
    end
    ok_t(shown ~= nil)
    same({ base, 1, SKILL_UI.FireRing[2] }, {
      #engine.nodes, visible_scenes(), req(shown.Name .. "_icon").Image,
    })
  end)

  it("场景拒写换图时不显示旧技能，恢复后原地显示最新技能", function()
    boot(ACC_AUTO)
    snap(1, nil, SKILLS.INK_BOMB, nil, SNAP_DT)
    local scene, icon = req("skill_scene_1"), req("skill_scene_1_icon")
    local count, block = #engine.nodes, fail_on(icon, "Image", "hold")
    snap(2, nil, SKILLS.AUTO_TURRET, nil, SNAP_DT)
    ok_t(block.n > 0)
    assert.is_false(scene.Visible)
    snap(3, nil, SKILLS.VACUUM, nil, SNAP_DT)
    block.allow()
    adv()
    same({ true, SKILL_UI.Vacuum[2], count }, { scene.Visible, icon.Image, #engine.nodes })
    same(rgba_t({ 42, 224, 183 }), req("skill_scene_1_icon_mark_1").Color)
  end)

  it("场景角标创建失败回收半成品，不阻断模型与 HUD", function()
    local _, restore = boot(ACC_AUTO, function(create, world, kind, values)
      if values.Name == "skill_scene_1_icon_mark_2" then return nil end
      return create(world, kind, values)
    end)
    restore()
    ok_t(req("skill_scene_1").removed_from_parent)
    ok_t(req("skill_scene_1_icon").removed_from_parent)
    snap(1, nil, SKILLS.FIRE_RING, nil, SNAP_DT)
    assert_skill_ui(SKILLS.FIRE_RING)
    local shown = nil
    for _, node in ipairs(engine.nodes) do
      if type(node.Name) == "string" and node.Name:match("^skill_scene_%d+$")
        and not node.removed_from_parent and node.Visible
      then
        shown = node
      end
    end
    ok_t(#engine.render_units > 0 and shown ~= nil)
    eq(SKILL_UI.FireRing[2], req(shown.Name .. "_icon", true).Image)
  end)

  it("场景图标节点释放失败保留引用，dispose 返回错误并可重试完成", function()
    for _, mode in ipairs({ "throw", "false" }) do
      boot(ACC_AUTO)
      snap(1, nil, SKILLS.INK_BOMB, nil, SNAP_DT)
      local scene, icon = req("skill_scene_1"), req("skill_scene_1_icon")
      local orig, refuse = scene.RemoveFromParent, true
      scene.RemoveFromParent = function(self)
        if refuse then
          if mode == "throw" then error("场景节点移除失败") end
          return false
        end
        return orig(self)
      end
      local ok, err = Boot.dispose()
      assert.is_false(ok, mode)
      ok_t(type(err) == "string" and #err > 0, mode)
      ok_t(not scene.removed_from_parent, mode .. " 未释放节点引用须保留")
      refuse = false
      ok_t(Boot.dispose(), mode .. " 再次 dispose 应重试成功")
      ok_t(scene.removed_from_parent and icon.removed_from_parent, mode)
      ok_t(Boot.dispose(), mode .. " 重复 dispose 幂等")
    end
  end)

  it("技能按钮拒写期间切换或清空技能，恢复时只应用最新值", function()
    boot(ACC_AUTO)
    snap(1)
    local icon, btn = req("skill_cast_icon"), skill_btn()
    local img = fail_on(icon, "Image", "hold")
    snap(2, nil, SKILLS.INK_BOMB)
    same({ true, "", true }, {
      skill_btn_ready(), icon.Image, req("skill_cast_caption").Text == SKILL_UI[SKILLS.INK_BOMB][1],
    })
    ok_t(img.n >= 1)
    -- 拒写期间切换另一技能，解除拦截后下一帧应用最新图标并可释放最新技能。
    snap(3, nil, SKILLS.FIRE_RING)
    same({ "", true }, { icon.Image, req("skill_cast_caption").Text == SKILL_UI[SKILLS.FIRE_RING][1] })
    img.allow()
    adv()
    same({ SKILL_UI[SKILLS.FIRE_RING][2], SKILL_UI[SKILLS.FIRE_RING][1] }, {
      icon.Image, req("skill_cast_caption").Text,
    })
    local casts = collect_cmds(MSG.CAST_SKILL)
    click_skill_btn()
    eq(1, #casts)
    eq(SKILLS.FIRE_RING, casts[1].skill)
    adv(1.01)
    assert.is_true(skill_btn_ready())

    -- 关闭按钮首次报错时在下一帧重试关闭；尚未成功关闭但 held_skill 已清空，点击不应上报。
    local off = fail_on(btn, "TouchEnabled", "once")
    snap(4, nil, nil)
    same({ false, true, 1 }, { btn.Visible, btn.TouchEnabled, off.n })
    click_skill_btn()
    eq(1, #casts)
    adv()
    same({ false, false, 2 }, { btn.Visible, btn.TouchEnabled, off.n })
    off.allow()

    -- 启用拒写期间清空技能，解除拦截后保持隐藏且不再尝试启用。
    boot(ACC_AUTO)
    snap(7)
    local btn2 = skill_btn()
    local on = fail_on(btn2, "TouchEnabled", "hold")
    snap(8, nil, SKILLS.MUD_SWAMP)
    same({ true, false }, { btn2.Visible, btn2.TouchEnabled })
    ok_t(on.n >= 1)
    snap(9, nil, nil)
    on.allow()
    adv()
    same({ false, false }, { btn2.Visible, btn2.TouchEnabled })
    local settled = on.n
    adv()
    eq(settled, on.n)
  end)

  it("永久禁用原生 CoreGui 拒写后保持待同步并在后续帧重试恢复", function()
    boot(false)
    local cgt = _G.Enums.CoreGuiType
    local jd = fail_core_gui_toggle("JumpButton", "hold", false, "引擎拒绝禁用原生动作按钮")
    ok_t(Boot.init(ACC_AUTO))
    ok_t(jump_enabled(), "初始禁用失败后 JumpButton 仍未关闭")
    for _, key in ipairs(DISABLED_CORE_BTNS) do
      if key ~= "JumpButton" then
        assert.is_false(engine.starter_gui:GetCoreGuiEnabled(cgt[key]), key .. " 其余永久禁用控件")
      end
    end
    local n0 = jd.n
    ok_t(n0 >= 1)
    adv()
    ok_t(jd.n > n0 and jump_enabled(), "拒写期间后续帧持续重试且不误报成功")
    local n1 = jd.n
    jd.allow()
    adv()
    same({ false, true }, { jump_enabled(), jd.n > n1 })
    jd.restore()
  end)

  it("技能底环投影重试：松手与隐藏路径拒写后在后续帧恢复期望颜色", function()
    boot(ACC_AUTO)
    snap(1, nil, SKILLS.INK_BOMB)
    adv()
    local btn = req("skill_cast_disc")
    assert_fields(btn.Color, rgba_t(UiTokens.COLOR.HUD_SKILL_RING))
    skill_btn().OnTouchBegan:Fire(fake.local_player)
    assert_fields(btn.Color, rgba_t(UiTokens.COLOR.HUD_SKILL_RING_PRESS))
    local rel = fail_on(btn, "Color", "hold", "引擎拒绝松手底环染色")
    skill_btn().OnTouchEnded:Fire(fake.local_player)
    ok_t(rel.n >= 1)
    assert_fields(btn.Color, rgba_t(UiTokens.COLOR.HUD_SKILL_RING_PRESS))
    rel.allow()
    adv()
    assert_fields(btn.Color, rgba_t(UiTokens.COLOR.HUD_SKILL_RING))

    boot(ACC_AUTO)
    snap(1, nil, SKILLS.INK_BOMB)
    adv()
    btn = req("skill_cast_disc")
    skill_btn().OnTouchBegan:Fire(fake.local_player)
    assert_fields(btn.Color, rgba_t(UiTokens.COLOR.HUD_SKILL_RING_PRESS))
    local hide = fail_on(btn, "Color", "hold", "引擎拒绝隐藏恢复底环")
    snap(2, nil, nil)
    same({ false, true }, { skill_btn_ready(), hide.n >= 1 })
    assert_fields(btn.Color, rgba_t(UiTokens.COLOR.HUD_SKILL_RING_PRESS))
    hide.allow()
    adv()
    assert_fields(btn.Color, rgba_t(UiTokens.COLOR.HUD_SKILL_RING))
    same({ false }, { skill_btn_ready() })
  end)

  it("写拦截/重入/幂等缓存与恢复（14 项场景）", function()
    boot(ACC)
    local hud, color = assert(Boot.create_hud()), assert(Boot.create_color_panel())
    local score, cmask, ls, ss, sc = req("stat_score_value"), req("color_modal_mask"), nil, nil, nil

    local function src(v) return { local_entity_id = 7, snakes = { { entity_id = 7, score = v } } } end

    assert(Boot.on_message(function()
      hud:Update(src(41))
      ls = score.Text
    end))
    snap(1, nil, nil, nil, nil, 10, 20)
    same({ "41", "41" }, { ls, score.Text })
    intercept(engine.camera, function()
      hud:Update(src(42))
      color:set_visible(false)
      ss, sc = score.Text, cmask.Visible
    end, "Pitch")
    adv(1 / 60)
    same({ "42", false, "42", false }, { ss, sc, score.Text, cmask.Visible })
    ok_t(Boot.dispose())
    local writes = 0
    for _, n in ipairs(engine.nodes) do
      ok_t(n.removed_from_parent)
      intercept(n, function() writes = writes + 1 end)
    end
    for _, p in ipairs({ hud, color }) do
      p:Update(src(99))
      p:set_visible(p == color)
      ok_t(p:Relayout(720, 1280))
    end
    go({ "bi", ACC }, { "a", 1 / 60 })
    eq(0, writes)

    boot(ACC)
    local r1, disposed = {}, false
    assert(Boot.on_message(function(m)
      r1[#r1 + 1] = m.seq
      if m.seq == 1 then snap(2) end
      if m.seq ~= 1 then disposed = Boot.dispose() end
    end))
    snap(1)
    same({ 1 }, r1)
    local panel, err = Boot.create_hud()
    same({ { 1, 2 }, true, true, "panel_disposed", nil }, {
      r1, disposed, req("hud_card_bg").removed_from_parent, err, panel,
    })

    go({ "b", ACC_AUTO }, { "u", { "color_modal_mask", true, "hud_card_bg", false } })
    assert.is_false(js_enabled())
    local parent, manual = {}, nil
    local mhud = assert(Boot.create_hud(parent))
    for _, n in ipairs(engine.nodes) do
      if n.Name == "hud_card_bg" and n.Parent == parent then manual = n end
    end
    go({ "m", mhud, "set_visible", true }, { "a", 1 / 60 }, { "u", { assert(manual), true } })
    local fh = fail_on(manual, "Visible", "hide", "引擎拒绝隐藏独立 HUD")
    go(
      { "m", mhud, "set_visible", false }, { "a", 1 / 60 }, { "s", 1, nil, nil, nil, 1 / 60 },
      { "u", { "color_modal_mask", false, "hud_card_bg", true, manual, true } }
    )
    assert.is_true(js_enabled())
    ok_t(fh.n > 0)
    fh.allow()
    go({ "m", mhud, "set_visible", false }, { "u", { manual, false } })

    boot(ACC)
    local r2 = {}
    assert(Boot.on_message(function(m)
      r2[#r2 + 1] = m.seq
      if m.seq == 1 then
        for s = 1, 3 do snap(s) end
      elseif m.seq == 2 then
        for s = 4, 5 do snap(s) end
      elseif m.seq == 4 then
        Boot.dispose()
      end
    end))
    snap(1)
    for _, exp in ipairs({ { 1 }, { 1, 2, 3 }, { 1, 2, 3, 4 } }) do
      same(exp, r2)
      if #exp < 4 then adv(1 / 60) end
    end
    assert.is_nil(Boot.view())
    ok_t(Boot.init(ACC))
    assert(Boot.on_message(function(m) r2[#r2 + 1] = m.seq end))
    adv(1 / 60)
    same({ 1, 2, 3, 4 }, r2)

    local allow = false
    boot(false)
    local orig_ib = engine.user_input_service.InputBegan.Connect
    local r_sk = patch(engine.user_input_service.InputBegan, "Connect", function(sig, cb)
      if not allow then error("sim_skill_conn_fail") end
      return orig_ib(sig, cb)
    end)
    local orig_create = _G.World.CreateUnit
    local r_cr = patch(_G.World, "CreateUnit", function(w, ut, vals)
      if type(vals) == "table" and vals.Name == "hud_card_bg" then return nil end
      return orig_create(w, ut, vals)
    end)
    ok_t(Boot.init(ACC_AUTO))
    same({ 0, { 0, 0, 0, 0, 0 }, false }, { jump_lcount(), input_lcounts(), jump_enabled() })
    go({ "s", 1, nil, SKILLS.INK_BOMB }, { "c", "btn_toggle_leaderboard" })
    allow = true
    r_cr()
    go({ "a", 1.01 })
    same({ 0, { 1, 1, 1, 2, 1 }, false }, { jump_lcount(), input_lcounts(), jump_enabled() })
    expect_ui({ "hud_card_bg", "*" })
    go({ "c", "leaderboard_close" })
    assert_skill_ui(SKILLS.INK_BOMB)
    local casts = collect_cmds(MSG.CAST_SKILL)
    click_skill_btn()
    eq(1, #casts)
    eq(SKILLS.INK_BOMB, casts[1].skill)
    r_sk()

    for _, cancel in ipairs({ false, true }) do
      go({ "b", ACC_AUTO }, { "s", 1 })
      assert.is_true(js_enabled())
      local jfh = fail_js_toggle("hold", false, "引擎拒绝隐藏原生摇杆")
      go({ "s", 2, "revive" }, { "u", { "hud_card_bg", false, "revive_modal_mask", false } })
      same({ true, 1 }, { js_enabled(), jfh.n })
      if cancel then
        go(
          { "s", 3 },
          { "u", { "hud_card_bg", true, "revive_modal_mask", false } }
        )
        assert.is_true(js_enabled())
        local b0 = jfh.n
        adv(1 / 60)
        eq(b0, jfh.n)
      else
        jfh.allow()
        go({ "a", 1 / 60 }, { "u", { "hud_card_bg", false, "revive_modal_mask", true } })
        same({ false, 2 }, { js_enabled(), jfh.n })
      end
      jfh.restore()
    end

    for _, cancel in ipairs({ false, true }) do
      go({ "b", ACC_AUTO }, { "s", 1, nil, SKILLS.INK_BOMB })
      assert_skill_ui(SKILLS.INK_BOMB)
      local sfh = fail_on(skill_btn(), "Visible", "hold", "引擎拒绝隐藏技能按钮")
      go({ "s", 2, "revive" }, { "u", { "hud_card_bg", false, "revive_modal_mask", false } })
      same({ true, true }, { skill_btn().Visible, sfh.n >= 1 })
      if cancel then
        go(
          { "s", 3, nil, SKILLS.INK_BOMB },
          { "u", { "hud_card_bg", true, "revive_modal_mask", false } }
        )
        sfh.allow()
        go({ "a", 1 / 60 }, { "u", { "hud_card_bg", true, "revive_modal_mask", false } })
        assert_skill_ui(SKILLS.INK_BOMB)
      else
        sfh.allow()
        go({ "a", 1 / 60 }, { "u", { "hud_card_bg", false, "revive_modal_mask", true } })
        same({ false, false }, { skill_btn().Visible, skill_btn().TouchEnabled })
      end
    end

    local function with_obs(fn, ...)
      local obs = observe_flushes()
      local res = table.pack(pcall(fn, ...))
      obs.stop()
      ok_t(res[1], tostring(res[2]))
      return obs, table.unpack(res, 2, res.n)
    end

    local obs, _, dirs = with_obs(mount_joystick, true)
    local jw, orig_set_cg, cgt = {}, engine.starter_gui.SetCoreGuiEnabled, _G.Enums.CoreGuiType
    go({ "jd", 1, 0 })
    engine.starter_gui.SetCoreGuiEnabled = function(self, gui_type, enabled)
      if gui_type == cgt.Joystick then jw[#jw + 1] = { enabled, obs.depth } end
      return orig_set_cg(self, gui_type, enabled)
    end
    Boot.on_message(function(m)
      if m.seq == 2 then go({ "s", 3, "revive" }, { "s", 4 }) end
    end)
    snap(2)
    local b = obs.flushes
    go({ "a" }, { "u", { "revive_modal_mask", false } })
    same({ b + 1, {}, true, { { -1, 0 }, { 0, 0 } } }, { obs.flushes, jw, js_enabled(), dirs })
    go({ "je" })
    eq(2, #dirs)
    go({ "jd", 1, 0 }, { "s", 5, "revive" }, { "u", { "revive_modal_mask", true } })
    same({ b + 2, false, { { false, 1 } } }, { obs.flushes, js_enabled(), jw })
    engine.starter_gui.SetCoreGuiEnabled = orig_set_cg

    local obs2, score_d, rev_d = with_obs(boot, ACC_AUTO), {}, {}
    intercept(req("stat_score_value"), function(_, v)
      if v == "5" then score_d[#score_d + 1] = obs2.depth end
    end, "Text")
    intercept(req("revive_modal_mask"), function(_, v)
      if v == true then rev_d[#rev_d + 1] = obs2.depth end
    end, "Visible")
    local fb = obs2.flushes
    for _, c in ipairs({ { 1, nil, 1, score_d }, { 2, nil, 1, score_d }, { 3, "revive", 2, rev_d } }) do
      snap(c[1], c[2])
      same({ fb + c[3], { 1 } }, { obs2.flushes, c[4] })
    end

    boot(ACC_AUTO)
    local s2, rec = req("stat_score_value"), {}
    local old_s, sw, vw = s2.Text, fail_on(s2, "Text", "once"), fail_js_toggle("once", true, "引擎拒绝显示原生摇杆")
    assert.is_false(js_enabled())
    Boot.on_message(function(m) rec[#rec + 1] = m.seq end)
    snap(1)
    same({ 1, 1, old_s, false, { 1 } }, { vw.n, sw.n, s2.Text, js_enabled(), rec })
    snap(2, nil, nil, nil, nil, 11, 20)
    same({ 2, 2, "5", true, { 1, 2 } }, { vw.n, sw.n, s2.Text, js_enabled(), rec })
    vw.restore()

    local orig_is_studio = fake.run_service.IsStudio
    for _, studio_mode in ipairs({ "false", "missing", "error", "str_true", "num_one", "table" }) do
      if studio_mode == "false" then
        fake.run_service.IsStudio = function() return false end
      elseif studio_mode == "missing" then
        fake.run_service.IsStudio = nil
      elseif studio_mode == "error" then
        fake.run_service.IsStudio = function() error("studio probe failed") end
      elseif studio_mode == "str_true" then
        fake.run_service.IsStudio = function() return "true" end
      elseif studio_mode == "num_one" then
        fake.run_service.IsStudio = function() return 1 end
      else
        fake.run_service.IsStudio = function() return {} end
      end
      go({ "b", ACC_AUTO }, { "u", { "gm_toggle", H.NIL, "gm_drawer", H.NIL } })
      same({ nil, false, "gm_disabled" }, {
        fake.remote_events[DevConfig.GM_CHANNEL], Boot.send_gm({ action = "quick.max" }),
      })
      for _, n in ipairs(engine.nodes) do assert.is_nil(string.match(n.Name, "^gm_"), n.Name) end
    end
    fake.run_service.IsStudio = orig_is_studio

    Boot.dispose()
    fake.remote_events[DevConfig.GM_CHANNEL] = nil
    local orig_run_service = fake.services.RunService
    fake.services.RunService = nil
    local init_ok, init_err = Boot.init(ACC_AUTO)
    same({ false, "run_service_unavailable", nil, false, "not_initialized" }, {
      init_ok, init_err, fake.remote_events[DevConfig.GM_CHANNEL], Boot.send_gm({ action = "quick.max" }),
    })
    fake.services.RunService = orig_run_service
    boot(ACC_AUTO)

    local tracked = {
      "stat_score_value", "color_1_card", "gm_tab_attr", "gm_tab_attr_text",
      "gm_body_score_value", "gm_status", "leaderboard_tab_kills", "leaderboard_row_1_value",
    }
    local counts, score_tw = {}, 0
    for _, n in ipairs(tracked) do counts[n] = 0 end
    local _, unhook_cu = boot(false, { counts, function(n, vals)
      local name = vals.Name
      intercept(n, function(k)
        counts[name] = counts[name] + 1
        if name == "stat_score_value" and k == "Text" then score_tw = score_tw + 1 end
      end)
    end })
    local col = count_color_new()
    local gm_ok, gm_err = pcall(with_studio, function()
      go(
        { "bi", ACC_AUTO }, { "u", { "gm_toggle", "*", "gm_drawer", "*" } },
        { "s", 1, nil, SKILLS.INK_BOMB, 10, DT }, { "s", 2, nil, SKILLS.INK_BOMB, 10, DT },
        { "c", "btn_toggle_leaderboard" }
      )
      assert.is_not_nil(fake.remote_events[DevConfig.GM_CHANNEL])
      local wire, before_c, tab = push_board(1, "kills", 1, 8), {}, req("leaderboard_tab_kills")
      expect_ui({ "leaderboard_row_1_value", "8" })
      for _, k in ipairs(tracked) do before_c[k] = counts[k] end
      local cb = col.calls
      go(
        { "s", 3, nil, SKILLS.INK_BOMB, 10, DT }, { "s", 4, nil, SKILLS.INK_BOMB, 10, DT },
        { "f", fake:remote(CH.LEADERBOARD).OnClientEvent, wire },
        { "f", tab.OnClicked, fake.local_player }, { "f", tab.OnTouchEnded }
      )
      same({ before_c, cb }, { counts, col.calls })
      click("leaderboard_close")
      local sb = score_tw
      go(
        { "s", 5, nil, SKILLS.INK_BOMB, 42, DT },
        { "u", { "stat_score_value", "42", "gm_body_score_value", "42" } }
      )
      eq(sb + 1, score_tw)
    end)
    unhook_cu()
    col.restore()
    ok_t(gm_ok, tostring(gm_err))

    boot(ACC_AUTO)
    col = count_color_new()
    local pal = UiTokens.COLOR
    local blue, press, dis = rgba_t(pal.BTN_BLUE), rgba_t(pal.BTN_BLUE_PRESS), rgba_t(pal.BTN_DISABLED)
    local sel, shop = req("color_1_button"), req("revive_shop_" .. Protocol.UPGRADES.SNAKE_BODY .. "_button")
    assert_fields(sel, { TouchEnabled = true, Color = blue })
    local sel_w, bc = fail_on(sel, "Color", "once"), col.calls
    sel.OnTouchBegan:Fire()
    same({ 1, blue }, { sel_w.n, sel.Color })
    sel.OnTouchBegan:Fire()
    same({ 2, bc + 2, press }, { sel_w.n, col.calls, sel.Color })
    snap(1, "revive")
    go({ "c", "revive_open_shop_button", false, DT })
    assert_fields(sel, { TouchEnabled = false, Color = dis })
    bc = col.calls
    sel.OnTouchEnded:Fire()
    same({ 3, bc }, { sel_w.n, col.calls })
    expect_ui({
      "revive_mode_keep_revive_button", { TouchEnabled = false, Color = dis },
      shop, { TouchEnabled = true, Color = blue },
    })
    local shop_w = fail_on(shop, "Color", "count")
    go({ "f", shop.OnTouchBegan }, { "f", shop.OnTouchEnded }, { "f", shop.OnTouchEnded })
    same({ 0, bc, blue }, { shop_w.n, col.calls, shop.Color })
    col.restore()

    local tw = { revive_countdown_caption = 0, revive_shop_title = 0 }
    boot(ACC_AUTO, { tw, function(n, vals)
      local name = vals.Name
      if n.Text ~= nil and n.Text ~= "" then tw[name] = tw[name] + 1 end
      intercept(n, function()
        tw[name] = tw[name] + 1
        if name == "revive_shop_title" and tw[name] == 1 then error("引擎拒绝文案") end
      end, "Text")
    end })
    expect_ui({ "revive_countdown_caption", "免费复活倒计时", "revive_shop_title", "" })
    same({ revive_countdown_caption = 1, revive_shop_title = 1 }, tw)
    go({ "a", 1 / 60 }, { "u", { "revive_shop_title", "永久强化" } })
    same({ revive_countdown_caption = 1, revive_shop_title = 2 }, tw)
  end)

  it("缺 UI/World 降级，Players 兼容，SE RemoteEvent、3D 渲染容错与 Host.mount 11 项故障矩阵", function()
    boot(AUTO)
    ok_t(Boot.dispose())
    ok_t(Boot.dispose())
    assert.is_nil(Boot.view())
    assert_no_subs()
    local removed = 0
    for _, n in ipairs(engine.nodes) do
      if n.removed_from_parent or n.destroyed then removed = removed + 1 end
    end
    ok_t(removed > 0)
    restore_engine()
    restore_engine, engine, fake.local_player.PlayerGui = nil, nil, nil
    ok_t(Boot.init(AUTO))
    assert.is_not_nil(Boot.view())
    Boot.dispose()

    local function test_get_players(list, ret, verify)
      for _, p in ipairs(list) do ps:add_online(p) end
      local r_gp = patch(ps, "GetPlayers", function() return ret end)
      ok_t(Host.mount())
      verify()
      ok_t(Host.dispose())
      r_gp()
      for _, p in ipairs(list) do fake:remove_player(p) end
    end

    local p1, p2 = fake:make_player("dict-1"), fake:make_player("dict-2")
    test_get_players({ p1, p2 }, { second_key = p2, first_key = p1 }, function()
      for _, p in ipairs({ p1, p2 }) do
        eq("loaded", Host.get_account_status(p.UserId))
        HH.enter_and_select(fake, p, 1, 4)
      end
      fake:advance_time(SNAP_DT)
      for _, p in ipairs({ p1, p2 }) do
        eq(p.UserId, assert(assert(HH.latest_snapshot_for(fake, p)).local_player).account_id)
      end
    end)

    local players, expected, call_base = {}, {}, #fake:account_store().calls
    for i = 1, 12 do
      players[i] = fake:make_player("arr-user-" .. i)
      expected[i] = players[i].UserId
    end
    test_get_players(players, players, function()
      local loaded = {}
      for i = call_base + 1, #fake:account_store().calls do
        local call = fake:account_store().calls[i]
        if call.op == "GetAsync" then loaded[#loaded + 1] = call.key end
      end
      same(expected, loaded)
    end)

    local orig_new = fake.RemoteEvent.New
    local r_new = patch(fake.RemoteEvent, "New", function(name)
      local r = orig_new(name)
      fake:tag_engine_type(r, "RemoteEvent")
      return r
    end)
    fake:with_engine_type(function() go({ "hm" }, { "bi", ACC }) end)
    r_new()
    go({ "bd" }, { "hd" })

    local function has_near(x, z)
      for _, u in ipairs(engine.render_units) do
        if u.Position ~= nil and math.abs(u.Position.x - x) < 1 and math.abs(u.Position.z - z) < 1 then return true end
      end
      return false
    end

    boot(false)
    _G.Vector3 = { New = function(x, y, z)
      return setmetatable({}, {
        __index = { x = x, y = y, z = z },
        __newindex = function() error("Vector3 component is read-only") end,
      })
    end }
    go({ "hm" }, { "add", fake.local_player }, { "bi", ACC_AUTO }, { "s", 1, nil, nil, nil, nil, 12, -8 })
    ok_t(pcall(adv, 1 / 60, 61))
    -- 首包推进 61 帧受限 Dead Reckoning 封顶 3 拍（1.0 m），蛇头停在 (13, -8) 不再发散。
    ok_t(has_near(13, -8))
    assert_fields(assert(engine.camera.Focus), { x = H.near(13, 5), z = H.near(-8, 5) })

    Host.dispose()
    local destroyed = 0
    boot(ACC_AUTO, { "RenderUnit", function(u)
      local b = intercept(u, function() error("render position rejected") end, "Position")
      local rd = b.Destroy
      b.Destroy = function()
        destroyed = destroyed + 1
        rd()
      end
    end }, { host = true })
    snap(1, nil, nil, nil, nil, 12, -8)
    ok_t(pcall(adv, 1 / 60, 10))
    ok_t(math.abs(assert(engine.camera.Focus).x - 12) < 5 and #engine.render_units > 0)
    eq(#engine.render_units, destroyed)

    local fail_pos, in_rec, rec_w = false, false, 0
    boot(ACC_AUTO, { "RenderUnit", function(u)
      intercept(u, function()
        if fail_pos then error("transient position failure") end
        if in_rec then rec_w = rec_w + 1 end
      end, "Position")
    end })
    go(
      { "s", 1, nil, nil, nil, nil, 3, 4 }, { "a", 1 / 30, 30 }, { "s", 2, nil, nil, nil, nil, 20, -5 },
      { "f", rs.FrameUpdate, 0 }
    )
    fail_pos = true
    rs.FrameUpdate:Fire(1)
    fail_pos, in_rec = false, true
    for _ = 1, 5 do rs.FrameUpdate:Fire(0) end
    in_rec = false
    ok_t(rec_w > 0 and has_near(20, -5))

    local function assert_counts(n, with_lose, label)
      same({ n, n, n, n, n }, lcounts(
        fake.heartbeat, ps.PlayerAdded, ps.PlayerRemoving,
        fake:remote(CH.COMMAND).OnServerEvent, fake.commodity_service.GoodsPurchaseCompleted
      ), label)
      if with_lose then eq(n, fake.local_player.LoseClient:listener_count(), label) end
    end

    local function arrange_case(c)
      if c[6] then ps:add_online(fake.local_player) end
      if c[3] == "prop" then
        if c[4] == fake.remote_events then fake:remote(c[5]) end
        local orig = c[4][c[5]]
        return patch(c[4], c[5], setmetatable({}, { __index = function(_, k)
          if k == c[8] then error("prop fault") end
          return orig[k]
        end }))
      elseif c[3] == "err" then
        return patch(c[4], c[5], "sim_fault", true)
      end
      local orig, n = fake.RemoteEvent.New, 0
      return patch(fake.RemoteEvent, "New", function(name)
        n = n + 1
        if c[3] == "new4" and n == 4 then error("sim_new_fail") end
        if c[3] == "no_srv" and name == CH.COMMAND then
          return { FireAllClients = function() end }
        end
        return orig(name)
      end)
    end

    local function chk_loaded() eq("loaded", Host.get_account_status("acc-1")) end

    local function chk_lose() eq(1, fake.local_player.LoseClient:listener_count()) end

    local function chk_enter()
      fake:add_player(fake.local_player)
      assert.is_not_nil(enter_select(3).local_player)
    end

    local cases = {
      { "GetPlayers 属性", "players_unavailable", "prop", fake.services, "Players", nil, nil, "GetPlayers" },
      { "Task.Spawn 属性", "task_service_unavailable", "prop", fake.services, "Task", nil, nil, "Spawn" },
      { "初始 Task:Spawn", "initial_player_join_failed", "err", fake.task_service, "Spawn", true, chk_loaded },
      { "初始 LoseClient:Connect", "initial_player_join_failed", "err",
        fake.local_player.LoseClient, "Connect", true, chk_lose },
      { "GetPlayers 调用", "get_players_failed", "err", ps, "GetPlayers" },
      { "RemoteEvent.New 第 4 次", "remote_event_unavailable", "new4" },
      { "RemoteEvent 缺 OnServerEvent", "remote_event_unavailable", "no_srv" },
      { "GetDataStore 调用", "data_store_unavailable", "err", fake.data_store_service, "GetDataStore" },
      { "GoodsPurchase Connect", "host_connect_failed", "err",
        fake.commodity_service.GoodsPurchaseCompleted, "Connect", false, chk_enter },
      { "FireClient 属性", "remote_event_unavailable", "prop", fake.remote_events, CH.SNAPSHOT, nil, nil, "FireClient" },
      { "FireAllClients 属性", "remote_event_unavailable", "prop", fake.remote_events, CH.SNAPSHOT, nil, nil,
        "FireAllClients" },
    }
    eq(11, #cases)
    for _, c in ipairs(cases) do
      go({ "hd" }, { "rem", fake.local_player })
      local restore = arrange_case(c)
      same({ false, c[2] }, { Host.mount() }, c[1])
      assert_counts(0, true, c[1])
      restore()
      ok_t(Host.mount(), c[1])
      assert_counts(1, false, c[1])
      if c[7] ~= nil then c[7]() end
      ok_t(Host.dispose(), c[1])
      fake:remove_player(fake.local_player)
    end
  end)

  it("Bootstrap.init 7 项故障矩阵与 auto_mount 迟挂/限频/榜单/非法 dt/三阶段冷启动", function()
    boot(false)

    local function arrange_boot(kind)
      local orig, n, created = fake.RemoteEvent.New, 0, {}
      if kind == "fu_nil" then return patch(rs, "FrameUpdate", { Connect = nil }) end
      if kind == "fu_err" then return patch(rs.FrameUpdate, "Connect", "sim_frame_fail", true) end
      if kind == "fire" then
        return patch(fake:remote(CH.COMMAND), "FireServer", "sim_enter_fail", true), #engine.nodes
      end
      local orphan = { destroyed = false, used = false, FireAllClients = function() end }
      orphan.Destroy = function() orphan.destroyed = true end
      local r1 = patch(fake.RemoteEvent, "New", function(name)
        n = n + 1
        if kind == "new3" and n == 3 then error("sim_client_new_fail") end
        if kind == "ev_bad" and name == CH.EVENT then return { OnClientEvent = {} } end
        if kind == "orphan" and name == CH.EVENT and not orphan.used then
          orphan.used = true
          return orphan
        end
        local rem = orig(name)
        if kind == "ev_conn" then
          rem.Destroy = function(self) self.remote_destroyed = true end
          created[#created + 1] = rem
        end
        return rem
      end)
      if kind ~= "ev_conn" then return r1, orphan end
      local r2 = patch(fake:remote(CH.EVENT).OnClientEvent, "Connect", "fail_after_remotes", true)
      return function()
        r2()
        r1()
      end, created
    end

    local cases = {
      { "RemoteEvent.New 第 3 次", ACC, "new3" },
      { "EVENT Connect 销毁已建实例", AUTO, "ev_conn", function(created)
        ok_t(#created > 0)
        for _, rem in ipairs(created) do ok_t(rem.remote_destroyed == true) end
      end },
      { "EVENT 缺 Connect", ACC, "ev_bad" },
      { "EVENT 缺 OnClientEvent 销毁孤儿", AUTO, "orphan", function(o) ok_t(o.destroyed) end },
      { "FrameUpdate 缺 Connect", AUTO, "fu_nil" },
      { "首发 FireServer 抛错回滚 UI 与信号", AUTO, "fire", function(n0)
        ok_t(#engine.nodes > n0)
        for i = n0 + 1, #engine.nodes do
          local nd = engine.nodes[i]
          ok_t(nd.removed_from_parent, nd.Name)
          same({ 0, 0, 0, 0 }, lcounts(nd.OnClicked, nd.OnTouchBegan, nd.OnTouchMoved, nd.OnTouchEnded), nd.Name)
        end
      end },
      { "FrameUpdate.Connect 抛错", AUTO, "fu_err" },
    }
    eq(7, #cases)
    for _, c in ipairs(cases) do
      Boot.dispose()
      local restore, ctx = arrange_boot(c[3])
      local ok, err = Boot.init(c[2])
      same({ false, "string", nil }, { ok, type(err), Boot.view() }, c[1])
      if c[4] ~= nil then c[4](ctx) end
      restore()
      assert_no_subs()
      ok_t(Boot.init(c[2]), c[1])
      assert.is_not_nil(Boot.view(), c[1])
      ok_t(Boot.dispose(), c[1])
    end

    local res = { x = 1280, y = 720 }
    boot(false, { res = res })
    local r_jconn = patch(engine.user_input_service.JoystickMove, "Connect", "sim_joy_fail", true)
    local dirs = collect_cmds(MSG.DIRECTION_INPUT)
    ok_t(Boot.init(AUTO))
    assert.is_not_nil(Boot.view())
    assert_no_custom_js()
    local c_t, l_b = req("color_title"), req("btn_toggle_leaderboard")
    assert_no_custom_skill_btn()
    -- JoystickMove 连接失败后，已先连上的 JoystickStart 须由 Spoke 清理回滚；ClickEggyJump 不再订阅。
    same({ { 0, 0, 0 }, 0 }, { js_lcounts(), jump_lcount() })
    res.x, res.y = 720, 1280
    r_jconn()
    adv(0.5)
    same({ 0, 0, 0 }, js_lcounts())
    adv(0.6)
    same({ { 1, 1, 1 }, 0, c_t, l_b }, {
      js_lcounts(), jump_lcount(), req("color_title"), req("btn_toggle_leaderboard"),
    })
    local layout = UiLayout.new_frame()
    ok_t(UiLayout.compute_into(720, 1280, layout))
    rect(l_b, layout.leaderboard_toggle, 1280, "既有榜单开关")
    rect(req("combat_banner_bg"), layout.combat_banner, 1280, "竖屏战斗通知避开 GM 入口")
    go({ "s", 1 }, { "jd", 1, 0 }, { "a", DT })
    ok_t(js_enabled() and not jump_enabled() and #dirs > 0)

    local creates = 0
    boot(AUTO, function(raw, w, ut, vals)
      local n = raw(w, ut, vals)
      if ut ~= "RenderUnit" then creates = creates + 1 end
      if type(n) == "table" and type(vals) == "table" and tostring(vals.Name or ""):match("^hud_") then
        intercept(n, function() error("hud size fail") end, "Size")
      end
      return n
    end)
    adv(1 / 30)
    local after_first = creates
    adv(0.5)
    eq(after_first, creates)

    local missing = true
    boot(AUTO, { "btn_toggle_leaderboard", function(n)
      if missing then n.OnClicked = nil end
    end }, { host = true })
    enter_select(3)
    local first_t = req("btn_toggle_leaderboard")
    ok_t(first_t.removed_from_parent or first_t.destroyed)
    missing = false
    go(
      { "a", 1.2 }, { "c", "btn_toggle_leaderboard", true },
      { "u", { "leaderboard_close", true }, true }
    )

    local refuse = true
    boot(ACC_AUTO, { "leaderboard_tab_revives", function(n)
      if refuse then
        n.OnClicked.Connect = function() error("拒绝连接复活榜签") end
      end
    end })
    local ftab = req("leaderboard_tab_kills")
    same({ true, true, 0 }, {
      req("leaderboard_modal_mask").removed_from_parent, ftab.removed_from_parent, ftab.OnClicked:listener_count(),
    })
    expect_ui({ "leaderboard_modal_mask", H.NIL }, true)
    refuse = false
    go(
      { "a", 1.2 }, { "u", { "leaderboard_modal_mask", false }, true }, { "s", 1 },
      { "c", "btn_toggle_leaderboard", true }, { "u", { "leaderboard_modal_mask", false, "leaderboard_title", true }, true },
      { "p", 1, "kills", 1, 17 }, { "p", 2, "revives", 1, 23 }
    )
    local boards = { { "kills", "17" }, { "revives", "23" } }
    for i = 1, #boards do
      local sel = boards[i % #boards + 1]
      click("leaderboard_tab_" .. sel[1], true)
      for _, b in ipairs(boards) do
        local act, tab = b[1] == sel[1], req("leaderboard_tab_" .. b[1], true)
        local tint = UiTokens.COLOR.CARD_WHITE
        if act then tint = UiTokens.COLOR.CARD_SELECTED end
        same(rgba_t(tint), tab.Color, b[1])
        expect_ui({ "leaderboard_row_1_value", sel[2], "leaderboard_platform_coins", false }, true)
      end
    end

    local failed = 0
    boot(ACC_AUTO, function(raw, w, ut, vals)
      if vals.Name == "leaderboard_modal_mask" and failed == 0 then
        failed = failed + 1
        error("拒绝首次自动榜单遮罩")
      end
      return raw(w, ut, vals)
    end)
    eq(1, failed)
    expect_ui({ "leaderboard_modal_mask", H.NIL }, true)
    local cmask, manual = req("color_modal_mask", true), assert(Boot.create_leaderboard_panel())
    local mmask, before, amask = req("leaderboard_modal_mask", true), #engine.nodes, nil
    expect_ui({ cmask, true, mmask, false })
    adv(1.2)
    for i = before + 1, #engine.nodes do
      if engine.nodes[i].Name == "leaderboard_modal_mask" then amask = engine.nodes[i] end
    end
    go(
      { "u", { cmask, true, assert(amask), false, mmask, false } },
      { "s", 1 }, { "c", "btn_toggle_leaderboard", true }, { "u", { amask, false, cmask, false, mmask, false } },
      { "c", "leaderboard_close", true }, { "m", manual, "set_visible", true }, { "u", { mmask, true } },
      { "s", 2 }, { "u", { mmask, true } },
      { "m", manual, "set_visible", false }, { "u", { mmask, false, amask, false } }
    )

    go({ "bd" }, { "bi", AUTO })
    local cmd_rem, sent = fake:remote(CH.COMMAND), 0
    local orig = cmd_rem.FireServer
    local r_fs = patch(cmd_rem, "FireServer", function(r, p)
      sent = sent + 1
      return orig(r, p)
    end)
    local base = sent
    fake:advance_frame(nil)
    for _, dt in ipairs({ 0 / 0, math.huge, -math.huge }) do fake:advance_frame(dt) end
    eq(base, sent)
    adv(0.7)
    ok_t(sent > base)
    r_fs()

    go({ "bd" }, { "bi", ACC })
    r_fs = patch(cmd_rem, "FireServer", "simulated_network_down", true)
    local ok_e, err_e = assert(Boot.input()):enter_room()
    same({ false, "string" }, { ok_e, type(err_e) })
    assert.is_false(Boot.send(H.enter_message(9, "send-after-net-down")))
    r_fs()

    boot(false)
    local lp = fake.local_player
    local gui, eui = lp.PlayerGui, lp.PlayerGui.EuiManager
    ps.LocalPlayer, lp.PlayerGui = nil, nil
    go({ "hm" }, { "bi", AUTO })
    local view = assert(Boot.view())
    go({ "u", { "color_title", H.NIL } }, { "a", 1 / 60 }, { "s", 1, nil, nil, nil, 1 / 60, 12, -8, true })
    same({ { 0, 0, 0 }, nil }, { js_lcounts(), view.local_entity_id })
    for _, st in ipairs({
      { function() ps.LocalPlayer = lp end, true },
      { function() lp.PlayerGui = { EuiManager = nil } end, false },
    }) do
      st[1]()
      go({ "a", 1 / 60 }, { "u", { "color_title", H.NIL } })
      if st[2] then
        eq(7, view.local_entity_id)
        snap(2, nil, nil, nil, 1 / 60, 12, -8, true)
        eq(7, view.local_entity_id)
      end
    end
    lp.PlayerGui.EuiManager = eui
    go(
      { "a", 1 / 60 },
      { "u", { "color_title", "*", "stat_score_caption", "*", "revive_countdown_caption", "*",
        "leaderboard_title", "*", "btn_toggle_leaderboard", "*" } }
    )
    assert_no_custom_js()
    assert_no_custom_skill_btn()
    assert_disabled_core_gui()
    local after_mount = #engine.nodes
    adv(1 / 60, 60)
    same({ after_mount, { 1, 1, 1 }, 0, false }, { #engine.nodes, js_lcounts(), jump_lcount(), jump_enabled() })
    assert.is_not_nil(gui)
  end)

  it("服务端挂载与入场自动隐藏玩家原生蛋仔角色，离场与 dispose 断开 CharacterAdded", function()
    local p_online = fake:make_player("char-online")
    fake:add_player(p_online)
    same({ true, 0 }, { p_online.Character.Visible, p_online.CharacterAdded:listener_count() })

    ok_t(Host.mount())
    same({ false, 1 }, { p_online.Character.Visible, p_online.CharacterAdded:listener_count() })

    local respawn_online = { Visible = true }
    p_online.CharacterAdded:Fire(respawn_online)
    assert.is_false(respawn_online.Visible)

    local p_late = fake:make_player("char-late")
    same({ true, 0 }, { p_late.Character.Visible, p_late.CharacterAdded:listener_count() })
    fake:add_player(p_late)
    same({ false, 1 }, { p_late.Character.Visible, p_late.CharacterAdded:listener_count() })

    local respawn_late = { Visible = true }
    p_late.CharacterAdded:Fire(respawn_late)
    assert.is_false(respawn_late.Visible)

    fake:remove_player(p_late)
    eq(0, p_late.CharacterAdded:listener_count())
    local after_remove = { Visible = true }
    p_late.CharacterAdded:Fire(after_remove)
    assert.is_true(after_remove.Visible)

    ok_t(Host.dispose())
    eq(0, p_online.CharacterAdded:listener_count())
    local after_dispose = { Visible = true }
    p_online.CharacterAdded:Fire(after_dispose)
    assert.is_true(after_dispose.Visible)
  end)

  it("平台入口按需读取投币榜且保留平台顺序，贡献未映射不冒用付费榜", function()
    local queries = {}
    local function platform_queries()
      local out = {}
      for _, kind in ipairs(queries) do
        if kind ~= "archive" then out[#out + 1] = kind end
      end
      return out
    end
    fake.services.RankService = {
      GetEmbedRankListAsync = function(_, kind)
        queries[#queries + 1] = kind
        return {
          { rank_key = "zeta", ranking = 1, score = 13 },
          { rank_key = "alpha", ranking = 2, score = 13 },
        }
      end,
    }
    boot(AUTO, { host = true })
    queries = {}
    local count = #engine.nodes
    click("btn_toggle_leaderboard")
    click("leaderboard_platform_contribution")
    expect_ui({ "leaderboard_empty", "平台贡献榜暂未开放", "leaderboard_self", false })
    same({}, platform_queries())
    click("leaderboard_platform_coins")
    same({ "coin" }, platform_queries())
    expect_ui({ "leaderboard_podium_1_player", "zeta", "leaderboard_podium_2_player", "alpha",
      "leaderboard_podium_2_value", "13", "leaderboard_self", false })
    click("leaderboard_tab_revives")
    click("leaderboard_platform_coins")
    eq(1, #platform_queries())
    eq(count, #engine.nodes)
  end)

  it("选色未出生也能主动查两榜，完整榜领奖台与本人复用出生缓存", function()
    fake:account_store().data["acc-1"] = HH.make_account_record(0, 0, nil, 3, 17)
    HH.set_rank_score(fake, "kills", "acc-1", 17)
    HH.set_rank_score(fake, "revives", "acc-1", 3)
    HH.set_rank_score(fake, "revives", "other", 6)
    boot(AUTO, { host = true })
    click("btn_toggle_leaderboard")
    expect_ui({ "leaderboard_modal_mask", true, "leaderboard_podium_1_value", "17",
      "leaderboard_self_rank", "我的名次 1", "leaderboard_self_value", "17" })
    click("leaderboard_tab_revives")
    expect_ui({ "leaderboard_podium_1_player", "other", "leaderboard_self_rank", "我的名次 2",
      "leaderboard_self_value", "3" })
    key_down("Escape")
    expect_ui({ "color_modal_mask", true })
    click("color_3_button", false, "snap")
    click("btn_toggle_leaderboard")
    expect_ui({ "leaderboard_row_1_value", "6", "leaderboard_modal_mask", false })
    local queries = { kills = 0, revives = 0 }
    for _, call in ipairs(fake.rank_service.calls) do
      if call.rank_type == "archive" then
        for board, id in pairs(HH.ARCHIVE_ID) do
          if call.key == tostring(id) then queries[board] = queries[board] + 1 end
        end
      end
    end
    same({ kills = 1, revives = 1 }, queries)
  end)

  it("战斗开榜期间近场空格预缓冲保持 150 ms，完整榜仍阻断操控", function()
    for _, case in ipairs({ { 2, 0.149, 1 }, { 2, 0.151, 0 }, { 10, 0.1, 0 } }) do
      local input, dirs = mount_joystick(false)
      local casts = collect_cmds(MSG.CAST_SKILL)
      click("btn_toggle_leaderboard")
      expect_ui({ "leaderboard_modal_mask", true, "leaderboard_platform_contribution", true,
        "leaderboard_platform_coins", true, "color_modal_mask", false })
      key_down("W")
      input.JoystickMove:Fire(1, 0, 1)
      key_down("Space")
      click_skill_btn()
      same({ false, 0, 0 }, { js_enabled(), #dirs, #casts })
      input.JoystickEnd:Fire()
      key_up("W")
      key_up("Space")
      click("leaderboard_close")
      expect_ui({ "color_modal_mask", true })
      local message = make_snap(1)
      message.pickups = {
        { entity_id = 77, pickup_kind = SKILLS.FIRE_RING, pool = Protocol.PICKUP_POOLS.NATURAL, x_m = case[1], y_m = 0 },
      }
      fake:remote(CH.SNAPSHOT):FireAllClients(assert(enc_env(message)))
      adv()
      click("btn_toggle_leaderboard")
      key_down("Space")
      adv(case[2])
      snap(2, nil, SKILLS.FIRE_RING)
      eq(case[3], #casts, tostring(case[2]))
    end
  end)

  it("战斗榜展开中换手只接收当前摇杆，左右施放与关榜不断向", function()
    local native, dirs = mount_joystick(true)
    local casts, joy = collect_cmds(MSG.CAST_SKILL), req("right_joystick")
    snap(2, nil, SKILLS.INK_BOMB)
    click("btn_toggle_leaderboard")
    click("btn_settings")
    native.JoystickMove:Fire(1, 0, 1)
    same({ -1, 0 }, dirs[#dirs])
    adv()
    click("pref_hand")
    same({ 0, 0 }, dirs[#dirs])
    assert.is_false(js_enabled())
    expect_ui({ joy, VT_ON, "leaderboard_title", true, "pref_hand_text", "左手技能" })
    adv()
    joy.OnValueChanged:Fire(0, 1)
    same({ 0, -1 }, dirs[#dirs])
    local events = #dirs
    native.JoystickEnd:Fire()
    click_skill_btn()
    key_down("Space")
    key_up("Space")
    eq(1, #casts)
    adv()
    snap(3, nil, SKILLS.FIRE_RING)
    key_down("Space")
    key_up("Space")
    eq(2, #casts)
    key_down("Escape")
    key_up("Escape")
    expect_ui({ "leaderboard_title", false, joy, VT_ON })
    eq(events, #dirs)
    click("btn_toggle_leaderboard")
    joy.OnValueChanged:Fire(0, 0)
    same({ 0, 0 }, dirs[#dirs])
    click("pref_hand")
    ok_t(js_enabled())
    adv()
    native.JoystickMove:Fire(-1, 0, 1)
    same({ 1, 0 }, dirs[#dirs])
    click("leaderboard_close")
    same({ 1, 0 }, dirs[#dirs])
    eq(1, joy.OnValueChanged:listener_count())
  end)

  it("战斗开榜不断向，摇杆、键鼠与技能按钮并发可用，关闭和 Escape 不切战斗态", function()
    local input, dirs = mount_joystick(true)
    local casts = collect_cmds(MSG.CAST_SKILL)
    snap(2, nil, SKILLS.INK_BOMB)
    key_down("W")
    adv()
    click("btn_toggle_leaderboard")
    same({ { 0, -1 } }, dirs)
    assert.is_true(js_enabled() and skill_btn_ready())
    expect_ui({ "leaderboard_modal_mask", false, "leaderboard_title", true, "hud_card_bg", true,
      "leaderboard_platform_coins", false, "leaderboard_close", true })
    input.JoystickMove:Fire(1, 0, 1)
    same({ -1, 0 }, dirs[#dirs])
    adv()
    input.JoystickEnd:Fire()
    same({ 0, -1 }, dirs[#dirs])
    click_skill_btn()
    key_down("Space")
    eq(1, #casts)
    key_up("Space")
    adv()
    key_up("W")
    same({ 0, 0 }, dirs[#dirs])
    snap(3, nil, SKILLS.FIRE_RING)
    key_down("Space")
    eq(2, #casts)
    eq(SKILLS.FIRE_RING, casts[2].skill)
    key_down("Escape", true)
    expect_ui({ "leaderboard_title", true })
    key_up("Escape")
    key_down("Escape")
    expect_ui({ "leaderboard_title", false, "btn_toggle_leaderboard", true })
    click("btn_toggle_leaderboard")
    click("leaderboard_close")
    expect_ui({ "leaderboard_title", false, "hud_card_bg", true })
    assert.is_true(js_enabled())
  end)

  it("PC 端 WASD 方向映射、过滤、摇杆仲裁、五模式门控、失焦防卡键与回滚清理", function()
    local uis, dirs = mount_joystick(true)
    same({ 1, 1, 1, 2, 1 }, input_lcounts())
    local diag = -math.sqrt(0.5)

    local function expect_last(ex, ey, lbl)
      local last = assert(dirs[#dirs], lbl)
      ok_t(math.abs(last[1] - ex) <= 1e-6 and math.abs(last[2] - ey) <= 1e-6,
        string.format("%s: 期望 (%.4f, %.4f)，实际 (%.4f, %.4f)", lbl, ex, ey, last[1], last[2]))
    end

    -- 1. 单键 W/A/S/D、组合斜向 W+D 归一化、OS 连发去重、对冲归零与松键幂等。
    key_down("W")
    expect_last(0, -1, "单键 W（屏幕上 -> 世界 -Z）")
    local n_after_w = #dirs
    key_down("W")
    eq(n_after_w, #dirs, "OS 连发重复 InputBegan 不重复发包")

    adv()
    key_down("D")
    expect_last(diag, diag, "斜向 W+D 归一化到 (-√2/2, -√2/2)")

    adv()
    key_up("W")
    expect_last(-1, 0, "松开 W 后切回单键 D（屏幕右 -> 世界 -X）")

    adv()
    key_down("A")
    expect_last(0, 0, "A+D 对冲归零")
    adv()
    key_up("A")
    expect_last(-1, 0, "松开 A 后恢复单键 D")
    adv()
    key_up("D")
    expect_last(0, 0, "全部松键归零")
    local n_idle = #dirs
    adv()
    key_up("D")
    eq(n_idle, #dirs, "重复松键幂等不发多余零包")

    adv()
    key_down("S")
    expect_last(0, 1, "单键 S（屏幕下 -> 世界 +Z）")
    adv()
    key_down("W")
    expect_last(0, 0, "W+S 对冲归零")
    adv()
    key_up("W")
    expect_last(0, 1, "松开 W 后恢复单键 S")
    adv()
    key_up("S")
    expect_last(0, 0, "松开 S 归零")

    adv()
    key_down("A")
    expect_last(1, 0, "单键 A（屏幕左 -> 世界 +X）")
    adv()
    key_up("A")
    expect_last(0, 0, "松开 A 归零")

    -- 2. gameProcessedEvent、非键盘 UserInputType、非 WASD 键与非法 input_obj 过滤；InputEnded 不受 processed 拦截。
    local n_before_filter = #dirs
    adv()
    key_down("W", true)
    key_down("W", false, _G.Enums.UserInputType.MouseButton1)
    key_down("Space")
    uis.InputBegan:Fire(nil, false)
    uis.InputBegan:Fire(setmetatable({}, { __index = function() error("bad input") end }), false)
    eq(n_before_filter, #dirs, "processed/非键盘/无关键/异常对象均应忽略")
    assert.is_false(uis:IsKeyDown(_G.Enums.KeyCode.W), "非键盘与 processed 事件不得置位 IsKeyDown")

    key_down("W")
    expect_last(0, -1, "正常按下 W 生效")
    adv()
    key_up("W", true)
    expect_last(0, 0, "gameProcessedEvent=true 时 InputEnded 仍正常松键归零")

    -- 3. 相机旋转与非法基底回退：WASD 与摇杆映射保持完全一致。
    local rot_cf = { RightVector = { x = 0, y = 0, z = -1 }, LookVector = { x = -0.8, y = -0.6, z = 0 } }
    local bad_cf = { RightVector = { x = math.huge, y = 0, z = 0 }, LookVector = { x = 0, y = -0.8, z = -0.6 } }
    adv()
    engine.camera.CFrame = rot_cf
    key_down("W")
    expect_last(-1, 0, "旋转相机下 W 映射 LookVector 水平投影")
    adv()
    engine.camera.CFrame = rot_cf
    key_down("D")
    expect_last(diag, diag, "旋转相机下 W+D 归一化投影")
    adv()
    engine.camera.CFrame = rot_cf
    key_up("W")
    expect_last(0, -1, "旋转相机下 D 映射 RightVector 水平投影")
    adv()
    engine.camera.CFrame = rot_cf
    key_up("D")
    expect_last(0, 0, "旋转相机松键归零")

    adv()
    engine.camera.CFrame = bad_cf
    key_down("W")
    expect_last(0, -1, "非法相机基底回退 W -> (0, -1)")
    adv()
    engine.camera.CFrame = bad_cf
    key_up("W")
    expect_last(0, 0, "非法基底松键归零")
    engine.camera.CFrame = nil

    -- 4. 摇杆优先于 WASD；摇杆松手或回中后平滑接管仍按住的 WASD 方向。
    adv()
    key_down("W")
    expect_last(0, -1, "先按住 W")
    adv()
    go({ "jd", 1, 0 })
    expect_last(-1, 0, "摇杆激活时优先于 WASD")
    local n_joy = #dirs
    adv()
    key_down("D")
    key_up("D")
    eq(n_joy, #dirs, "摇杆活跃期间离散按键切换不覆盖摇杆")
    adv()
    go({ "je" })
    expect_last(0, -1, "摇杆松手后平滑接管仍按住的 W")

    adv()
    go({ "jd", 1, 0 })
    expect_last(-1, 0, "再次由摇杆接管")
    adv()
    go({ "jm", 0.01, 0, 0.01 })
    expect_last(0, -1, "摇杆回中死区后平滑接管仍按住的 W")
    adv()
    key_up("W")
    expect_last(0, 0, "最终松开 W 归零")

    -- 5. 窗口失焦丢 InputEnded：修改 _keys_down 后推进 1 帧自动防卡键。
    adv()
    key_down("W")
    expect_last(0, -1, "失焦测试先按住 W")
    uis._keys_down[_G.Enums.KeyCode.W] = false
    adv()
    expect_last(0, 0, "失焦丢 InputEnded 后推进 1 帧自动归零")

    adv()
    key_down("W")
    adv()
    key_down("D")
    expect_last(diag, diag, "失焦组合键先按住 W+D")
    uis._keys_down[_G.Enums.KeyCode.W] = false
    adv()
    expect_last(-1, 0, "仅丢 W 松键后推进 1 帧自动切到仍按住的 D")
    adv()
    key_up("D")
    expect_last(0, 0, "松开 D 归零")

    boot(ACC_AUTO, { gm = true })
    local gate_dirs = {}
    fake:remote(CH.COMMAND).OnServerEvent:Connect(function(_, payload)
      local m = Protocol.decode(payload)
      if m ~= nil and m.type == MSG.DIRECTION_INPUT then gate_dirs[#gate_dirs + 1] = { m.direction_x, m.direction_y } end
    end)
    key_down("W")
    eq(0, #gate_dirs, "SelectColor 模式下忽略按键按下")
    -- 保持 W 按住切入 HUD，切入瞬间自动同步并生效。
    snap(1)
    same({ { 0, -1 } }, gate_dirs, "切入 HUD 时按住的 W 自动生效")

    -- 切入 DevGM 立刻归零，DevGM 下忽略新按键。
    adv()
    click("gm_toggle")
    same({ 0, 0 }, gate_dirs[#gate_dirs], "切入 DevGM 立刻归零")
    local n_gm = #gate_dirs
    key_down("D")
    eq(n_gm, #gate_dirs, "DevGM 模式下忽略按下")

    adv()
    click("btn_toggle_leaderboard")
    ok_t(#gate_dirs > n_gm)
    adv()
    key_down("A")
    same({ 0, -1 }, gate_dirs[#gate_dirs], "开榜后 A 抵消 D，保留 W")
    adv()
    key_up("W")
    adv()
    key_up("D")
    adv()
    key_up("A")
    click("leaderboard_close")
    same({ 0, 0 }, gate_dirs[#gate_dirs], "榜内松键后无残留方向")

    adv()
    key_down("D")
    same({ -1, 0 }, gate_dirs[#gate_dirs], "HUD 按 D 生效")
    adv()
    click("btn_toggle_leaderboard")
    same({ -1, 0 }, gate_dirs[#gate_dirs], "切入 Leaderboard 保持 D")
    adv()
    click("leaderboard_close")
    same({ -1, 0 }, gate_dirs[#gate_dirs], "未松手关榜保持 D")

    -- 阵亡进 ReviveWaiting 立刻归零，期间忽略按键；松开 D 回 HUD 无残留。
    adv()
    snap(2, "revive")
    same({ 0, 0 }, gate_dirs[#gate_dirs], "进入 ReviveWaiting 立刻归零")
    local n_rev = #gate_dirs
    key_down("S")
    eq(n_rev, #gate_dirs, "ReviveWaiting 模式下忽略按下")
    key_up("D")
    key_up("S")
    snap(3)
    eq(n_rev, #gate_dirs, "复活回 HUD 无残留")

    -- 离开竞技场（left）立刻释放并归零。
    adv()
    key_down("W")
    same({ 0, -1 }, gate_dirs[#gate_dirs], "HUD 按 W 生效")
    adv()
    snap(4, "left")
    same({ 0, 0 }, gate_dirs[#gate_dirs], "离开竞技场立刻归零")
    local n_left = #gate_dirs
    key_down("A")
    eq(n_left, #gate_dirs, "离场后忽略按下")
    key_up("W")
    key_up("A")

    -- 7. InputEnded.Connect 抛错触发 Spoke 完整回滚全部 5 个信号，重试后恢复；dispose 断开全部 5 个连接并归零。
    boot(false)
    local r_end = patch(engine.user_input_service.InputEnded, "Connect", "sim_input_ended_fail", true)
    local rb_dirs = {}
    fake:remote(CH.COMMAND).OnServerEvent:Connect(function(_, payload)
      local m = Protocol.decode(payload)
      if m ~= nil and m.type == MSG.DIRECTION_INPUT then rb_dirs[#rb_dirs + 1] = { m.direction_x, m.direction_y } end
    end)
    ok_t(Boot.init(ACC_AUTO))
    same({ 0, 0, 0, 1, 0 }, input_lcounts(), "InputEnded 连接失败须回滚 move_input 全部 5 个输入信号（仅留 skill_input 的 InputBegan）")
    r_end()
    adv(1.1)
    same({ 1, 1, 1, 2, 1 }, input_lcounts(), "重试挂载后全部输入信号恢复")
    snap(1)
    key_down("W")
    same({ { 0, -1 } }, rb_dirs, "恢复挂载后 WASD 生效")
    adv()
    ok_t(Boot.dispose())
    same({ { { 0, -1 }, { 0, 0 } }, { 0, 0, 0, 0, 0 } }, { rb_dirs, input_lcounts() }, "dispose 归零并断开全部 5 个连接")
    key_down("D")
    key_up("D")
    eq(2, #rb_dirs, "dispose 后键盘事件不再触发方向包")
  end)

  it("近场空格只缓冲 150 ms，阵亡立即作废，发送被拒不锁键", function()
    for _, trial in ipairs({ { 0.150, 1 }, { 0.151, 0 }, { 0.050, 0, "revive" } }) do
      boot(ACC_AUTO)
      local casts = collect_cmds(MSG.CAST_SKILL)
      local message = make_snap(1)
      message.pickups = {
        { entity_id = 80, pickup_kind = SKILLS.INK_BOMB, pool = Protocol.PICKUP_POOLS.NATURAL, x_m = 4, y_m = 0 },
      }
      fake:remote(CH.SNAPSHOT):FireAllClients(assert(enc_env(message)))
      key_down("Space")
      key_up("Space")
      if trial[3] then snap(2, trial[3]) end
      adv(trial[1])
      snap(3, nil, SKILLS.INK_BOMB, 10, DT)
      eq(trial[2], #casts, trial[3] or tostring(trial[1]))
    end
    local remote, casts = fake:remote(CH.COMMAND), collect_cmds(MSG.CAST_SKILL)
    local send = remote.FireServer
    remote.FireServer = function() error("发送被拒") end
    click_skill_btn()
    assert_skill_ui(SKILLS.INK_BOMB)
    remote.FireServer = send
    adv()
    click_skill_btn()
    eq(1, #casts)
  end)

  it("混合输入跨帧等待权威确认，仍持有时超时恢复且只重试一次", function()
    boot(ACC_AUTO)
    local casts = collect_cmds(MSG.CAST_SKILL)
    snap(1, nil, SKILLS.DISGUISE_MINE)
    click_skill_btn()
    key_down("Space")
    key_up("Space")
    eq(1, #casts)
    adv(0.1)
    snap(2, nil, SKILLS.DISGUISE_MINE)
    key_down("Space")
    click_skill_btn()
    key_up("Space")
    eq(1, #casts, "仍在等待，同技能快照不能解锁")
    local btn = skill_btn()
    ok_t(btn.Visible and not btn.TouchEnabled)
    same(rgba_t(UiTokens.COLOR.HUD_ACCENT), btn.Color)
    eq("伪装地雷", req("skill_cast_caption").Text)
    eq(SKILL_UI[SKILLS.DISGUISE_MINE][2], req("skill_cast_icon").Image)
    adv(0.91)
    ok_t(skill_btn_ready())
    eq(1, #casts, "不自动补发等待期间的操作")
    local ready_y = req("skill_cast_icon_clip").Position.y
    key_down("Space")
    click_skill_btn()
    eq(2, #casts)
    ok_t(btn.Visible and not btn.TouchEnabled)
    ok_t(req("skill_cast_icon_clip").Position.y < ready_y, "空格提交同步下沉")
    same(rgba_t(UiTokens.COLOR.HUD_ACCENT), btn.Color)
    snap(3, "revive")
    assert.is_false(req("skill_cast_wave").Visible or req("skill_cast_caption").Visible)
  end)

  it("同拍施放又拾回同名技能：权威施放序号推进立即显示成功并可马上再放新道具", function()
    boot(ACC_AUTO)
    local casts = collect_cmds(MSG.CAST_SKILL)
    snap(1, nil, SKILLS.DISGUISE_MINE)
    assert_skill_ui(SKILLS.DISGUISE_MINE)
    click_skill_btn()
    eq(1, #casts)
    ok_t(not skill_btn_ready())
    adv(0.1)
    snap(2, nil, SKILLS.DISGUISE_MINE)
    eq(1, #casts, "权威序号未推进时不自动重发")
    ok_t(not skill_btn_ready())
    eq("伪装地雷", req("skill_cast_caption").Text)
    adv(0.1)
    local confirmed = make_snap(3, nil, SKILLS.DISGUISE_MINE)
    confirmed.snakes[1].skill_cast_seq = 1
    fake:remote(CH.SNAPSHOT):FireAllClients(assert(enc_env(confirmed)))
    fake:advance_frame(SNAP_DT)
    eq("已施放", req("skill_cast_caption").Text)
    ok_t(req("skill_cast_wave").Visible, "成功反馈立即出现")
    ok_t(skill_btn_ready(), "新拾回的同名道具可马上施放")
    eq(SKILL_UI[SKILLS.DISGUISE_MINE][2], req("skill_cast_icon").Image)
    click_skill_btn()
    eq(2, #casts, "新道具立即再次上报")
    eq(SKILLS.DISGUISE_MINE, casts[2].skill)
    adv(0.1)
    local replaced = make_snap(4, nil, SKILLS.INK_BOMB)
    replaced.snakes[1].skill_cast_seq = 2
    fake:remote(CH.SNAPSHOT):FireAllClients(assert(enc_env(replaced)))
    fake:advance_frame(SNAP_DT)
    eq("已施放", req("skill_cast_caption").Text)
    ok_t(skill_btn_ready())
    click_skill_btn()
    eq(3, #casts, "快照间隔内换新道具后可马上施放")
    eq(SKILLS.INK_BOMB, casts[3].skill)
  end)

  it("PC 端 Space 与右下技能按钮共享施放、严格过滤、同帧防重、五态纯边沿触发与回滚清理", function()
    boot(ACC_AUTO, { gm = true })
    local uis = engine.user_input_service
    local casts = collect_cmds(MSG.CAST_SKILL)

    -- 1. 战斗 HUD 下无技能按 Space 不上报；持有技能按 Space 恰好上报一次且不本地乐观消费。
    snap(1)
    key_down("Space")
    eq(0, #casts, "HUD 无技能时按 Space 不上报")
    key_up("Space")

    snap(2, nil, SKILLS.INK_BOMB, 10, DT)
    assert.is_true(skill_btn_ready())
    assert.is_false(jump_enabled())
    key_down("Space")
    eq(1, #casts, "HUD 持有技能时按 Space 恰好上报一次")
    eq(SKILLS.INK_BOMB, casts[1].skill)
    assert_skill_ui(SKILLS.INK_BOMB, true)
    key_up("Space")

    -- 2. 严格过滤：gameProcessedEvent、非 Keyboard、缺少 UserInputType、非 Space 及异常输入对象均静默忽略。
    adv()
    local before_filter = #casts
    key_down("Space", true)
    key_down("Space", false, _G.Enums.UserInputType.MouseButton1)
    key_down("Space", false, _G.Enums.UserInputType.Touch)
    uis.InputBegan:Fire({ KeyCode = _G.Enums.KeyCode.Space }, false)
    key_down("W")
    key_down("Escape")
    uis.InputBegan:Fire(nil, false)
    uis.InputBegan:Fire("invalid-input", false)
    uis.InputBegan:Fire(setmetatable({}, { __index = function() error("bad skill input") end }), false)
    eq(before_filter, #casts, "processed/非键盘/无 UserInputType/非 Space/异常对象均应静默忽略")
    key_up("W")
    key_up("Escape")

    -- 3. 单更新帧防重：同帧内 Space 与右下技能按钮任意先后顺序仅上报 1 次，不额外消耗限频配额，下一帧放行，跨 30 帧归零边界不误拦截。
    -- 先推进 6 拍回满 CAST_SKILL 令牌桶（capacity=3, refill_ticks=6），再在连续 3 帧各派发 2 次事件（共 6 次），验证 3 帧全部放行。
    adv(DT, 6)
    snap(3, nil, SKILLS.FIRE_RING, 10, DT)
    local base_c = #casts
    key_down("Space")
    click_skill_btn()
    eq(base_c + 1, #casts, "同帧先 Space 后技能按钮仅上报一次")
    eq(SKILLS.FIRE_RING, casts[#casts].skill)
    key_up("Space")

    snap(4, nil, SKILLS.VACUUM, 10, DT)
    click_skill_btn()
    snap(5, nil, SKILLS.GOLDEN_BELL)
    key_down("Space")
    eq(base_c + 2, #casts, "下一更新帧先技能按钮后 Space 仅上报一次")
    key_up("Space")

    adv()
    key_down("Space")
    snap(6, nil, SKILLS.GIANTIZE)
    key_down("Space")
    eq(base_c + 3, #casts, "同帧连续两次 Space 仅上报一次，且 3 帧内 3 次有效释放未因同帧防重白耗限频配额")
    key_up("Space")

    -- 推进整整 30 帧（RES_POLL_FRAMES 周期，且足够回满令牌），若误复用会归零的 frame_counter 将撞帧被误拦截。
    adv(DT, 30)
    key_down("Space")
    click_skill_btn()
    eq(base_c + 4, #casts, "跨 30 帧后应正常放行且同帧二次触发仍被防重")
    key_up("Space")

    boot(ACC_AUTO, { gm = true })
    uis = engine.user_input_service
    local edge_casts = collect_cmds(MSG.CAST_SKILL)

    -- 4a. SelectColor 期间按下并持续按住 Space，带技能切入 HUD 不自动释放。
    assert.is_false(skill_btn_ready())
    click_skill_btn()
    eq(0, #edge_casts, "SelectColor 下点击隐藏技能按钮不上报")
    key_down("Space")
    ok_t(uis:IsKeyDown(_G.Enums.KeyCode.Space), "SelectColor 按下后 IsKeyDown(Space) 为 true")
    eq(0, #edge_casts, "SelectColor 下按 Space 不上报")
    snap(1, nil, SKILLS.VACUUM, 10, DT)
    assert.is_true(skill_btn_ready())
    adv(DT, 2)
    eq(0, #edge_casts, "SelectColor 持续按住 Space 切入 HUD 绝不自动释放技能")
    key_up("Space")
    eq(0, #edge_casts, "松开 Space 不触发释放")
    adv()
    key_down("Space")
    eq(1, #edge_casts, "松开后重新按下 Space 才释放")
    eq(SKILLS.VACUUM, edge_casts[1].skill)
    key_up("Space")

    -- 4b. DevGM 期间按下并持续按住 Space，关闭 GM 回到 HUD 不自动释放。
    adv(DT, 6)
    click("gm_toggle")
    assert.is_false(skill_btn_ready())
    assert.is_false(jump_enabled())
    key_down("Space")
    ok_t(uis:IsKeyDown(_G.Enums.KeyCode.Space))
    eq(1, #edge_casts, "DevGM 下按 Space 不上报")
    click("gm_collapse")
    assert.is_true(skill_btn_ready())
    adv(DT, 2)
    eq(1, #edge_casts, "DevGM 持续按住 Space 切回 HUD 不自动释放")
    key_up("Space")
    adv()
    key_down("Space")
    eq(2, #edge_casts, "从 DevGM 回 HUD 松开重按 Space 才释放")
    key_up("Space")

    adv(1.01)
    click("btn_toggle_leaderboard")
    assert.is_true(skill_btn_ready())
    key_down("Space")
    ok_t(uis:IsKeyDown(_G.Enums.KeyCode.Space))
    eq(3, #edge_casts, "战斗榜下按 Space 上报")
    click("leaderboard_close")
    assert.is_false(skill_btn_ready(), "关榜不能解除技能等待确认")
    adv(DT, 2)
    eq(3, #edge_casts, "持续按住 Space 关榜不重复释放")
    key_up("Space")
    adv(1.01)
    key_down("Space")
    eq(4, #edge_casts, "关榜松开重按 Space 可释放")
    key_up("Space")

    -- 4d. ReviveWaiting 期间按下并持续按住 Space，复活带技能回 HUD 不自动释放；离场（left）也不释放。
    adv(DT, 6)
    snap(2, "revive", nil, 10, DT)
    assert.is_false(skill_btn_ready())
    key_down("Space")
    ok_t(uis:IsKeyDown(_G.Enums.KeyCode.Space))
    eq(4, #edge_casts, "ReviveWaiting 下按 Space 不上报")
    snap(3, nil, SKILLS.SPEED_BOOTS, 10, DT)
    assert.is_true(skill_btn_ready())
    adv(DT, 2)
    eq(4, #edge_casts, "ReviveWaiting 持续按住 Space 复活回 HUD 不自动释放")
    key_up("Space")
    adv()
    key_down("Space")
    eq(5, #edge_casts, "复活回 HUD 松开重按 Space 才释放")
    eq(SKILLS.SPEED_BOOTS, edge_casts[5].skill)
    key_up("Space")

    adv(DT, 6)
    snap(4, "left", nil, 10, DT)
    assert.is_false(skill_btn_ready())
    key_down("Space")
    eq(5, #edge_casts, "离场状态下按 Space 不上报")
    key_up("Space")

    -- 5. skill_input 的 InputBegan.Connect 失败须回滚自身且不影响 move_input；重试后恢复；dispose 断开全部监听且无副作用。
    boot(false)
    local orig_ib = engine.user_input_service.InputBegan.Connect
    local ib_calls = 0
    local r_ib = patch(engine.user_input_service.InputBegan, "Connect", function(sig, cb)
      ib_calls = ib_calls + 1
      if ib_calls == 2 then error("sim_skill_input_began_fail") end
      return orig_ib(sig, cb)
    end)
    local rb_casts = collect_cmds(MSG.CAST_SKILL)
    ok_t(Boot.init(ACC_AUTO))
    same({ 0, { 1, 1, 1, 1, 1 }, false }, { jump_lcount(), input_lcounts(), jump_enabled() },
      "skill_input 连接 InputBegan 失败须回滚自身且不影响 move_input；ClickEggyJump 不再订阅")
    r_ib()
    adv(1.1)
    same({ 0, { 1, 1, 1, 2, 1 }, false }, { jump_lcount(), input_lcounts(), jump_enabled() },
      "重试挂载后 skill_input 的 InputBegan 恢复")
    snap(1, nil, SKILLS.GOLDEN_BELL, 10, DT)
    assert.is_true(skill_btn_ready())
    local mounted_btn = skill_btn()
    key_down("Space")
    eq(1, #rb_casts, "恢复挂载后按 Space 正常释放技能")
    eq(SKILLS.GOLDEN_BELL, rb_casts[1].skill)
    key_up("Space")

    ok_t(Boot.dispose())
    same({ false, 0, { 0, 0, 0, 0, 0 } }, { jump_enabled(), jump_lcount(), input_lcounts() },
      "dispose 强制关闭 JumpButton 并断开全部技能与键盘输入监听")
    key_down("Space")
    key_up("Space")
    eq(0, mounted_btn.OnClicked:listener_count())
    mounted_btn.OnClicked:Fire()
    eq(1, #rb_casts, "dispose 后触发 Space 与旧技能按钮均无任何上报或报错")
  end)
end)
