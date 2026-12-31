local dkjson = require("dkjson")
local lfs = require("lfs")
local smoke = require("tools.smoke")
local pointer = require("tools.playtest_pointer")
local fake = require("tests.native.playtest_fake")

local function report_of(calls)
  local body = calls.files["D:/fake/repo/evidence/playtest-20261224-160000/report.json"]
  assert.is_string(body, "指针抽检必须落盘 report.json")
  return dkjson.decode(body)
end

local function near(a, b, eps)
  assert.is_true(math.abs(a - b) <= (eps or 1e-6), tostring(a) .. " 应接近 " .. tostring(b))
end

local function make_pointer_fake(extra)
  local state = { initial_pointer_mode = "SelectColor", has_local_snake = false }
  for k, v in pairs(extra or {}) do state[k] = v end
  return fake.make(state)
end

describe("真实桌面指针抽检参数与纯函数映射", function()
  it("CLI 支持 --tier pointer 与 --pointer-check 别名，拒绝档位冲突并在帮助中写明语义", function()
    local a = assert(smoke.parse_args({ "--tier", "pointer", "--timeout", "60" }))
    assert.are.equal("pointer", a.tier)
    local b = assert(smoke.parse_args({ "--pointer-check", "--allow-warnings" }))
    assert.are.equal("pointer", b.tier)
    assert.is_true(b.allow_warnings)
    assert.is_nil(smoke.parse_args({ "--pointer-check", "--tier", "matrix" }))
    local help = smoke.usage()
    for _, needle in ipairs({ "--tier <quick|core|matrix|pointer>", "--pointer-check", "skipped", "SendInput", "退出码 0" }) do
      assert.is_truthy(help:find(needle, 1, true), "帮助缺少 " .. needle)
    end
  end)

  it("UI 左下原点坐标经视口像素映射到屏幕与 Win32 SendInput 归一化坐标（含 4:3、16:9、多屏负偏移、DPI 与边界）", function()
    local vx, vy = pointer.ui_to_viewport(960, 720, { root_w = 1920, root_h = 1440, vp_w = 1166, vp_h = 874 })
    near(vx, 583); near(vy, 437)
    vx, vy = pointer.ui_to_viewport(480, 540, { root_w = 1920, root_h = 1080, vp_w = 1280, vp_h = 720 })
    near(vx, 320); near(vy, 360)

    local sx, sy = pointer.viewport_to_screen(320, 180, { left = -1920, top = -100 }, 1.5)
    near(sx, -1440); near(sy, 170)
    sx, sy = pointer.ui_to_screen(960, 720, {
      root_w = 1920, root_h = 1440, vp_w = 1166, vp_h = 874,
      viewport_screen = { left = 200, top = 100, width = 1749, height = 1311 },
    })
    near(sx, 200 + 1166 * 1.5 / 2, 0.01); near(sy, 100 + 874 * 1.5 / 2, 0.01)

    local vs = { left = -1920, top = -200, width = 5760, height = 2360 }
    local nx, ny = pointer.screen_to_sendinput(-1920, -200, vs)
    assert.are.equal(0, nx); assert.are.equal(0, ny)
    nx, ny = pointer.screen_to_sendinput(-1920 + 5759, -200 + 2359, vs)
    assert.are.equal(65535, nx); assert.are.equal(65535, ny)
    nx, ny = pointer.screen_to_sendinput(-99999, 99999, vs)
    assert.are.equal(0, nx); assert.are.equal(65535, ny)
    local norm = pointer.sendinput_path({ { x = -1920, y = -200 }, { x = 3840, y = 2160 } }, vs)
    assert.are.equal(2, #norm)
    assert.are.equal(0, norm[1].x)
    assert.is_true(norm[2].x >= 0 and norm[2].x <= 65535)
  end)

  it("正交拖拽与阵亡后另一落点拖拽路径离散插值正确且落点不同", function()
    local joy = { cx = 140, cy = 140, size = 180 }
    local ortho = pointer.orthogonal_drag_paths(joy, { steps = 8, distance_factor = 0.7 })
    assert.are.equal(9, #ortho.right)
    assert.are.equal(9, #ortho.up)
    near(ortho.right[1].x, 140); near(ortho.right[1].y, 140)
    near(ortho.right[#ortho.right].x, 140 + 63); near(ortho.right[#ortho.right].y, 140)
    near(ortho.up[#ortho.up].x, 140); near(ortho.up[#ortho.up].y, 140 + 63)

    local alt = pointer.alternate_drag_path(joy, 1, 0, { steps = 10 })
    assert.is_true(math.abs(alt[1].x - ortho.right[1].x) > 10, "换点起点 x 必须偏离盘心")
    assert.is_true(math.abs(alt[1].y - ortho.right[1].y) > 5, "换点起点 y 也必须偏离盘心")
    assert.is_true(alt[#alt].x > alt[1].x, "换点后仍沿指定方向移动")
  end)

  it("最小有符号角差、相机水平基底预期方向与转向显著性判定", function()
    near(pointer.wrap_angle(3 * math.pi), math.pi)
    near(pointer.signed_angle_diff(3.0, -3.0), -6.0 + 2 * math.pi)
    near(pointer.signed_angle_diff(0, -math.pi / 2), -math.pi / 2)

    local basis = { right_x = -1, right_z = 0, look_x = 0, look_z = -1 }
    local expected_right = pointer.expected_drag_heading(1, 0, basis)
    near(math.abs(expected_right), math.pi)
    near(pointer.expected_drag_heading(0, 1, basis), -math.pi / 2)

    local ok = pointer.evaluate_drag_turn(0.2, math.pi - 0.1, 1, 0, basis)
    assert.is_true(ok)
    assert.is_false(pointer.evaluate_drag_turn(0.2, 0.21, 1, 0, basis), "朝向几乎未变必须失败")
    local rotated_basis = { right_x = 0, right_z = -1, look_x = 1, look_z = 0 }
    near(pointer.expected_drag_heading(1, 0, rotated_basis), -math.pi / 2)
    assert.is_true(pointer.evaluate_drag_turn(0, -math.pi / 2 + 0.05, 1, 0, rotated_basis))

    assert.is_false(pointer.evaluate_drag_turn(0, 0.2, 1, 0, basis), "目标在 pi 仅转到 0.2 rad（离目标仍超 150 度）绝不可通过")
    assert.is_true(pointer.evaluate_drag_turn(0, math.pi - 0.6, 1, 0, basis))
    assert.is_false(pointer.evaluate_drag_turn(0, math.pi - 0.6, 1, 0, basis, { max_final_error_rad = 0.5 }))
    assert.is_true(pointer.evaluate_drag_turn(math.pi - 0.1, math.pi - 0.08, 1, 0, basis))
    local missing_basis_ok = pointer.expected_drag_heading(1, 0, nil)
    near(missing_basis_ok, math.pi)

    local rv = { mode = "ReviveWaiting", joystick = { visible = false } }
    local held = { mode = "HUD", joystick = { visible = true, w = 180 }, knob_dx = 40, knob_dy = 0, heading_rad = math.pi - 0.05 }
    assert.is_true(pointer.is_revive_joystick_hidden(rv))
    assert.is_true(pointer.judge_revive_drag(rv, held, 1, 0, basis, { before_heading = 0.2 }))
    held.knob_dx = 0
    assert.is_false(pointer.judge_revive_drag(rv, held, 1, 0, basis, { before_heading = 0.2 }))

    local native_held = {
      mode = "HUD", joystick = { visible = true, w = 194 },
      joystick_vec = { x = 1, y = 0 }, joystick_len = 48, heading_rad = math.pi - 0.05,
    }
    assert.is_true(pointer.judge_revive_drag(rv, native_held, 1, 0, basis, { before_heading = 0.2 }))
    native_held.joystick_vec = { x = 0, y = 0 }
    native_held.joystick_len = 0
    assert.is_false(pointer.judge_revive_drag(rv, native_held, 1, 0, basis, { before_heading = 0.2 }))
  end)

  it("松手归零要求圆点或原生摇杆向量/长度回中且连续两次朝向采样稳定", function()
    local a = { knob_dx = 1, knob_dy = -1, joystick_size = 180, heading_rad = 0.5 }
    local b = { knob_dx = -1, knob_dy = 0.5, joystick_size = 180, heading_rad = 0.51 }
    assert.is_true(pointer.check_release_centering(a, b))
    assert.is_false(pointer.check_release_centering(a, { knob_dx = 25, knob_dy = 0, joystick_size = 180, heading_rad = 0.5 }))
    assert.is_false(pointer.check_release_centering(a, { knob_dx = 0, knob_dy = 0, joystick_size = 180, heading_rad = 0.7 }))

    assert.is_true(pointer.check_release_centering(
      { joystick_vec = { x = 0, y = 0 }, joystick_len = 0, heading_rad = 0.5 },
      { joystick_vec = { x = 0, y = 0 }, joystick_len = 0, heading_rad = 0.51 }
    ))
    assert.is_false(pointer.check_release_centering(
      { joystick_vec = { x = 0, y = 0 }, joystick_len = 0, heading_rad = 0.5 },
      { joystick_vec = { x = 0, y = 0 }, joystick_len = 30, heading_rad = 0.5 }
    ))
    assert.is_false(pointer.check_release_centering(
      { joystick_vec = { x = 0, y = 0 }, joystick_len = 0, heading_rad = 0.5 },
      { joystick_vec = { x = 0.8, y = 0 }, joystick_len = 0, heading_rad = 0.5 }
    ))
  end)

  it("环境判定纯函数区分无窗口、跨桌面、虚拟屏无表面、最小化与零视口", function()
    for _, code in ipairs({ "CROSS_DESKTOP_UNREACHABLE", "VIRTUAL_DISPLAY_NO_SURFACE", "NO_CLIENT_WINDOW" }) do
      local d = pointer.evaluate_probe({ ok = false, code = code, reason = "测试诊断" }, 0, "")
      assert.are.equal("skipped", d.status)
      assert.are.equal(code, d.diagnostic)
    end
    assert.are.equal("skipped", pointer.evaluate_probe({ ok = true, minimized = true, visible = true }, 0, "").status)
    assert.are.equal("skipped", pointer.evaluate_probe({ ok = true, visible = true, viewport_screen = { width = 0, height = 0 } }, 0, "").status)
    assert.are.equal("skipped", pointer.evaluate_probe({ ok = false, code = "WINDOW_MINIMIZED" }, 1, "").status)
    assert.are.equal("skipped", pointer.evaluate_probe({ ok = false, code = "ZERO_VIEWPORT" }, 1, "").status)
    assert.are.equal("CROSS_DESKTOP_UNREACHABLE", pointer.evaluate_probe("INFO 诊断 CROSS_DESKTOP_UNREACHABLE", 1, "").diagnostic)
    assert.are.equal("failed", pointer.evaluate_probe({ ok = false, code = "POINTER_SCRIPT_ERROR" }, 0, "").status)
    assert.are.equal("failed", pointer.evaluate_probe("broken json not code", 1, "").status)
    assert.are.equal("failed", pointer.evaluate_probe(nil, 1, "crash").status)
    assert.are.equal("skipped", pointer.evaluate_probe({ ok = false, code = "NO_CLIENT_WINDOW" }, 1, "").status)
    assert.are.equal("failed", pointer.evaluate_probe({ ok = true, viewport_screen = { width = 100, height = 100 } }, 2, "exit 2").status)
    local ok_probe = {
      ok = true, visible = true, minimized = false,
      viewport_screen = { left = 10, top = 20, width = 1280, height = 720 },
    }
    assert.are.equal("ready", pointer.evaluate_probe(ok_probe, 0, "").status)
  end)
end)

describe("真实桌面指针抽检编排", function()
  it("榜内空格送达但权威持有未清空时失败，不继续阵亡流程", function()
    local deps, calls = make_pointer_fake({ pointer_space_noop = true })
    assert.are.equal(1, smoke.run(deps, { tier = "pointer", timeout = 3 }))
    local steps = report_of(calls).pointer.steps
    assert.is_true(steps.cast_click.ok)
    assert.is_false(steps.cast_space.ok)
    assert.is_nil(steps.revive_hidden)
  end)

  it("完整流程仅经外部 pwsh SendInput：选色点击、两正交拖拽与松手归零、阵亡隐藏自动复活后换点重拖，零信号直调", function()
    local deps, calls, prod = make_pointer_fake({})
    local opts = assert(smoke.parse_args({ "--tier", "pointer", "--timeout", "5" }))
    assert.are.equal(0, smoke.run(deps, opts))
    local report = report_of(calls)
    assert.is_true(report.ok)
    assert.are.equal("pointer", report.tier)
    assert.are.equal("passed", report.pointer.status)
    assert.is_string(report.play_session)
    for _, step in ipairs({
      "color_click", "turn_right", "release_right", "open_board", "turn_up", "release_up",
      "cast_click", "cast_space", "close_board", "open_shop", "shop_turn_right", "shop_release_right",
      "shop_cast_click", "close_shop",
      "revive_hidden", "revive_return", "alternate_drag", "revive_release",
    }) do
      assert.is_table(report.pointer.steps[step], "缺少步骤 " .. step)
      assert.is_true(report.pointer.steps[step].ok, "步骤应通过 " .. step)
    end

    local drags, clicks, releases = {}, 0, 0
    for _, ev in ipairs(calls.pointer_events) do
      if ev.action == "drag" then
        drags[#drags + 1] = ev
        assert.is_true(ev.no_release, "拖拽应支持保持按住以便观察摇杆圆点")
      elseif ev.action == "click" then clicks = clicks + 1
      elseif ev.action == "release" then releases = releases + 1 end
    end
    assert.are.equal(7, clicks, "只点选色、开关榜单和商城、两次施放，禁止点击付费控件")
    assert.are.equal(4, #drags)
    assert.is_true(releases >= 4)
    assert.is_true(math.abs(drags[1].points[1].x - drags[4].points[1].x) > 3, "复活后换点拖拽起点应与初次拖拽不同")
    assert.are.equal(0, #calls.directions, "绝不调用 Bootstrap.input():set_direction 充数")
    assert.is_true(prod.has_snake, "最终应已复活回到场内")
    for _, e in ipairs(calls.exec) do
      if e.code then
        assert.is_nil(e.code:find("OnClicked", 1, true), "禁止 OnClicked:Fire 信号直调")
        assert.is_nil(e.code:find("set_direction", 1, true), "禁止 set_direction 信号直调")
      end
    end
    assert.is_true(calls.stops >= 1)
    assert.are.equal(0, report.summary.errorCount)
    assert.are.equal(0, report.summary.warningCount)
  end)

  local target = { pid = 4242, http_port = 19858, map_id = "map-target", map_name = "目标地图" }
  local other = { pid = 8383, http_port = 19857, map_id = "map-other", map_name = "另一张地图" }
  local duplicate = { pid = 8383, http_port = 19857, map_id = target.map_id, map_name = target.map_name }
  local initial = { in_game_runtime = false, editor_state = "idle", map_id = target.map_id, map_name = target.map_name }

  for _, tc in ipairs({
    { name = "指定端口命中同图的唯一实例", selector = "19858", neighbor = duplicate },
    { name = "指定 PID 命中同图的唯一实例", selector = "4242", neighbor = duplicate },
    { name = "指定地图名", selector = "目标地图", neighbor = other },
    { name = "默认实例按 status.map_id 定位", neighbor = other },
  }) do
    it(tc.name .. " 后所有指针动作都绑定目标进程和窗口", function()
      local deps, calls = make_pointer_fake({
        initial_status = initial, editor_instances = { tc.neighbor, target },
      })
      local args = { "--tier", "pointer", "--timeout", "5" }
      if tc.selector then
        args[#args + 1], args[#args + 2] = "--editor-instance", tc.selector
      end
      assert.are.equal(0, smoke.run(deps, assert(smoke.parse_args(args))))
      assert.is_true(fake.has_arg(calls.pointer_calls[1], "probe"))
      assert.are.equal("4242", fake.arg_value(calls.pointer_calls[1], "-TargetPid"))
      assert.is_true(#calls.pointer_events > 0)
      for _, event in ipairs(calls.pointer_events) do
        assert.are.equal("4242", fake.arg_value(event.argv, "-TargetPid"), event.action)
        assert.are.equal("123456", fake.arg_value(event.argv, "-Hwnd"), event.action)
      end
      for _, argv in ipairs(calls.argv) do
        if fake.has_arg(argv, "play") or fake.has_arg(argv, "exec") then
          assert.are.equal("4242", fake.arg_value(argv, "--editor-instance"))
        end
      end
    end)
  end

  for _, tc in ipairs({
    { name = "端口属于另一张地图", selector = "19857", neighbor = other, code = "TARGET_INSTANCE_UNRESOLVED" },
    { name = "同名实例有歧义", selector = "目标地图", neighbor = duplicate, code = "TARGET_INSTANCE_AMBIGUOUS" },
    { name = "实例查询失败", list_exit = 1, code = "TARGET_INSTANCE_LIST_FAILED" },
    { name = "探针命中其他进程", pid = 8383, hwnd = 123456, code = "TARGET_PROCESS_MISMATCH" },
    { name = "探针返回空句柄", pid = 4242, hwnd = 0, code = "TARGET_WINDOW_INVALID" },
  }) do
    it(tc.name .. " 时停止试玩前置检查，零输入", function()
      local deps, calls = make_pointer_fake({
        initial_status = initial, editor_instances = { target, tc.neighbor }, editor_instances_exit = tc.list_exit,
        pointer_probe = { ok = true, hwnd = tc.hwnd, pid = tc.pid, viewport_screen = { width = 1280, height = 720 } },
      })
      assert.are.equal(1, smoke.run(deps, { tier = "pointer", editor_instance = tc.selector, timeout = 3 }))
      local report = report_of(calls)
      assert.are.equal("failed", report.pointer.status)
      assert.are.equal(tc.code, report.pointer.diagnostic)
      assert.are.equal(tc.pid and 1 or 0, #calls.pointer_calls)
      assert.are.equal(0, #calls.pointer_events)
      assert.are.equal(0, calls.plays)
    end)
  end

  for _, tc in ipairs({
    { name = "拖拽后朝向不变", opt = { pointer_drag_no_turn = true }, step = "turn_right" },
    { name = "拖拽后朝向朝反方向偏转", opt = { pointer_drag_wrong_sign = true }, step = "turn_right" },
    { name = "松手后摇杆圆点未归零", opt = { pointer_release_sticky = true }, step = "release_right" },
    { name = "GM 阵亡后未进入摇杆隐藏态", opt = { pointer_kill_noop = true }, step = "revive_hidden" },
  }) do
    it("失败注入：" .. tc.name .. " 时返回 1、释放鼠标并落盘失败报告", function()
      local deps, calls, prod = make_pointer_fake(tc.opt)
      assert.are.equal(1, smoke.run(deps, { tier = "pointer", timeout = 3 }))
      local report = report_of(calls)
      assert.is_false(report.ok)
      assert.are.equal("failed", report.pointer.status)
      assert.is_false(report.pointer.steps[tc.step].ok, "失败步骤 " .. tc.step)
      assert.is_false(prod.pointer_held, "失败后不能遗留按住状态")
      assert.is_true(calls.stops >= 1)
      assert.are.equal(0, #calls.directions)
    end)
  end

  it("蛇已朝向拖动目标时仍须观察到摇杆响应", function()
    local deps, calls = make_pointer_fake({ initial_heading = math.pi })
    local capture = deps.capture_split
    local first = true
    deps.capture_split = function(spec)
      if first and fake.has_arg(spec.argv, "drag") then
        first = false
        return 0, dkjson.encode({ ok = true, held = true }), ""
      end
      return capture(spec)
    end
    assert.are.equal(1, smoke.run(deps, { tier = "pointer", timeout = 3 }))
    local steps = report_of(calls).pointer.steps
    assert.is_false(steps.turn_right.ok)
    assert.are.equal("未响应", steps.turn_right.reason)
    assert.is_nil(steps.turn_up)
  end)

  it("成功报告保留转向角度和复活后再次开启保护的记录", function()
    local deps, calls, prod = make_pointer_fake({})
    assert.are.equal(0, smoke.run(deps, { tier = "pointer", timeout = 5 }))
    local pr = report_of(calls).pointer
    assert.is_true(pr.steps.revive_immortal and pr.steps.revive_immortal.ok)
    for name, step in pairs(pr.steps) do
      assert.is_true(step.ok, name)
      assert.is_nil(step.reason, "成功步骤不应带 reason: " .. name)
    end
    for _, name in ipairs({ "turn_right", "turn_up", "alternate_drag" }) do
      local detail = pr.steps[name].detail
      assert.is_table(detail, "缺少方向实测 detail: " .. name)
      assert.is_number(detail.expected_heading)
      assert.is_number(detail.signed_diff)
      assert.is_number(detail.error_after)
    end
    local actions = {}
    for _, command in ipairs(calls.gm_actions) do actions[#actions + 1] = command.action end
    assert.are.same({ "immortal.on", "skill.grant", "skill.grant", "skill.grant", "quick.kill", "immortal.on" }, actions)
    assert.is_true(prod.golden_ticks > 0, "复活后应重新开启金钟罩保护")
  end)

  it("出生靠近负边界时先向左再向下拖，复活后依据新位置换向", function()
    local deps, calls = make_pointer_fake({ pointer_x_m = -80, pointer_y_m = -60, revive_x_m = 80, revive_y_m = 10 })
    assert.are.equal(0, smoke.run(deps, { tier = "pointer", timeout = 5 }))
    local steps = report_of(calls).pointer.steps
    assert.is_true(steps.turn_left and steps.turn_left.ok)
    assert.is_true(steps.release_left and steps.release_left.ok)
    assert.is_true(steps.turn_down and steps.turn_down.ok)
    assert.is_true(steps.release_down and steps.release_down.ok)
    assert.is_nil(steps.turn_right)
    assert.is_nil(steps.turn_up)
    local drags = {}
    for _, ev in ipairs(calls.pointer_events) do
      if ev.action == "drag" then drags[#drags + 1] = ev end
    end
    assert.is_true(drags[1].points[#drags[1].points].x < drags[1].points[1].x, "首次负向水平拖拽屏幕应向左")
    assert.is_true(drags[2].points[#drags[2].points].y > drags[2].points[1].y, "第二次负向竖直拖拽屏幕应向下")
    assert.is_true(drags[4].points[#drags[4].points].x > drags[4].points[1].x, "复活点 x=80 时换点拖拽应沿世界 -x 即屏幕右方")
    near(steps.turn_left.detail.expected_heading, 0)
    near(steps.turn_down.detail.expected_heading, math.pi / 2)
    near(steps.alternate_drag.detail.expected_heading, math.pi)
  end)

  it("相机旋转后按世界方向选择复活后的拖动方向", function()
    local deps, calls = make_pointer_fake({
      camera_basis = { right_x = 0, right_z = -1, look_x = 1, look_z = 0 },
      revive_x_m = -71.43, revive_y_m = 58.14,
    })
    assert.are.equal(0, smoke.run(deps, { tier = "pointer", timeout = 5 }))
    local drag = report_of(calls).pointer.steps.alternate_drag
    assert.is_true(drag.ok)
    near(drag.detail.expected_heading, -math.pi / 2)
    near(drag.detail.error_after, 0)
  end)

  it("复活后保护命令发送失败时，停止换点拖拽并返回失败", function()
    local deps, calls, prod = make_pointer_fake({ revive_immortal_gm_fail = true })
    assert.are.equal(1, smoke.run(deps, { tier = "pointer", timeout = 3 }))
    local pr = report_of(calls).pointer
    assert.is_true(pr.steps.revive_hidden.ok)
    assert.is_true(pr.steps.revive_return.ok)
    assert.is_false(pr.steps.revive_immortal.ok)
    assert.is_nil(pr.steps.alternate_drag)
    local drags = 0
    for _, ev in ipairs(calls.pointer_events) do
      if ev.action == "drag" then drags = drags + 1 end
    end
    assert.are.equal(3, drags, "二次保护失败不得发送复活后拖拽")
    assert.is_false(prod.pointer_held)
  end)

  it("日志错误零容忍、--allow-warnings 放宽告警，最终日志检查在 play stop 前", function()
    local err_deps, err_calls = make_pointer_fake({ error_count = 2 })
    assert.are.equal(1, smoke.run(err_deps, { tier = "pointer", timeout = 3 }))
    local er = report_of(err_calls)
    assert.is_falsy(er.pointer.steps.color_click and er.pointer.steps.color_click.ok)
    assert.is_true(er.summary.errorCount >= 2)
    for _, argv in ipairs(err_calls.traces) do assert.is_string(fake.arg_value(argv, "--play-session")) end

    local warn_deps = make_pointer_fake({ warning_count = 2 })
    assert.are.equal(1, smoke.run(warn_deps, { tier = "pointer", timeout = 3 }))
    local allow_deps, allow_calls = make_pointer_fake({ warning_count = 2 })
    assert.are.equal(0, smoke.run(allow_deps, { tier = "pointer", timeout = 3, allow_warnings = true }))
    assert.are.equal(2, report_of(allow_calls).summary.warningCount)
  end)

  for _, probe_fixture in ipairs({
    { ok = false, code = "CROSS_DESKTOP_UNREACHABLE", reason = "隔离桌面" },
    { ok = false, code = "VIRTUAL_DISPLAY_NO_SURFACE", reason = "虚拟屏无表面" },
    { ok = false, code = "NO_CLIENT_WINDOW", reason = "无编辑器窗口" },
    { ok = true, visible = true, minimized = true, viewport_screen = { left = 0, top = 0, width = 100, height = 100 } },
    { ok = true, visible = true, minimized = false, viewport_screen = { left = 0, top = 0, width = 0, height = 0 } },
  }) do
    it("probe 返回 " .. tostring(probe_fixture.code or "不可见/最小化") .. " 时显式 skipped 且零拖拽零信号直调", function()
      local deps, calls = make_pointer_fake({ pointer_probe = probe_fixture })
      assert.are.equal(0, smoke.run(deps, { tier = "pointer", timeout = 3 }))
      local report = report_of(calls)
      assert.are.equal("skipped", report.status)
      assert.are.equal("skipped", report.pointer.status)
      assert.is_string(report.pointer.reason)
      assert.is_true(report.skipped == true)
      assert.are.equal(0, #calls.pointer_events, "跳过时不应发送任何点击或拖拽")
      assert.are.equal(0, calls.plays, "probe 不可用时不应启动新试玩轮")
      assert.are.equal(0, #calls.directions)
      for _, e in ipairs(calls.exec) do
        if e.code then
          assert.is_nil(e.code:find("OnClicked", 1, true))
          assert.is_nil(e.code:find("set_direction", 1, true))
        end
      end
    end)
  end

  it("J6/C3/J7/J8：脚本错误/非零退出/非法 JSON 返回 1，环境白名单跳过 0；immortal 与外部动作严格核验", function()
    local script_err, script_err_calls = make_pointer_fake({ pointer_probe = { ok = false, code = "POINTER_SCRIPT_ERROR", reason = "ps1 exception" } })
    assert.are.equal(1, smoke.run(script_err, { tier = "pointer", timeout = 3 }))
    local sr = report_of(script_err_calls)
    assert.are.equal("failed", sr.pointer.status)
    assert.is_false(sr.ok)

    local crash_deps, crash_calls = make_pointer_fake({ pwsh_exit = 1, pointer_probe = { ok = false, code = "POINTER_SCRIPT_ERROR" } })
    assert.are.equal(1, smoke.run(crash_deps, { tier = "pointer", timeout = 3 }))
    assert.is_false(report_of(crash_calls).ok)

    local json_deps, json_calls = make_pointer_fake({ pointer_probe = "not-a-json-and-no-skip-code" })
    assert.are.equal(1, smoke.run(json_deps, { tier = "pointer", timeout = 3 }))
    assert.are.equal("failed", report_of(json_calls).pointer.status)

    local immortal_deps, immortal_calls = make_pointer_fake({ immortal_gm_fail = true })
    assert.are.equal(1, smoke.run(immortal_deps, { tier = "pointer", timeout = 3 }))
    local ir = report_of(immortal_calls).pointer
    assert.is_false(ir.immortal_sent)

    local auto_deps, auto_calls = make_pointer_fake({ pointer_auto_revive_noop = true })
    assert.are.equal(1, smoke.run(auto_deps, { tier = "pointer", timeout = 3 }))
    local ar = report_of(auto_calls)
    assert.is_true(ar.pointer.steps.revive_hidden.ok)
    assert.is_false(ar.pointer.steps.revive_return.ok)

    local click_json_deps = make_pointer_fake({ pointer_click_bad_json = true })
    assert.are.equal(1, smoke.run(click_json_deps, { tier = "pointer", timeout = 3 }))

    local rel_deps, rel_calls = make_pointer_fake({ pointer_release_fail = true })
    assert.are.equal(1, smoke.run(rel_deps, { tier = "pointer", timeout = 3 }))
    assert.are.equal("failed", report_of(rel_calls).pointer.status)
    assert.is_false(report_of(rel_calls).pointer.release_ok)
  end)

  it("C2/S3：map_geom 透传 probe 的 dpi_scale 且官方分数坐标优先映射节点落点", function()
    local geom = {
      root_w = 1166, root_h = 874, vp_w = 1166, vp_h = 874,
      dpi_scale_x = 1.5, dpi_scale_y = 1.5,
      viewport_screen = { left = 100, top = 60, width = 1749, height = 1311 },
    }
    local sx, sy = pointer.ui_to_screen(200, 300, geom)
    near(sx, 100 + 200 * 1.5)
    near(sy, 60 + (874 - 300) * 1.5)
    local node_sx, node_sy = pointer.ui_to_screen_point(200, 300, geom, { ui_fx = 0.5, ui_fy = 0.25 })
    near(node_sx, 100 + 1749 * 0.5)
    near(node_sy, 60 + 1311 * 0.25)

    local deps, calls = make_pointer_fake({
      pointer_probe = {
        ok = true, visible = true, minimized = false, hwnd = 123456, pid = 4242,
        viewport_screen = { left = 100, top = 60, width = 1920, height = 1080 },
        virtual_screen = { left = 0, top = 0, width = 2560, height = 1440 },
        dpi_scale_x = 1.25, dpi_scale_y = 1.25, viewport_source = "child_client",
      },
    })
    assert.are.equal(0, smoke.run(deps, { tier = "pointer", timeout = 5 }))
    assert.is_true(#calls.pointer_events >= 4)
    local first_click = calls.pointer_events[1]
    assert.is_true(first_click.points[1].x > 100 and first_click.points[1].y > 60)
  end)

  for _, tc in ipairs({
    { name = "官方投影按按钮局部中心换算左上原点屏幕坐标", world = { x = 1022, y = 488 }, x = 842, y = 440 },
    { name = "缺少转换接口时按父链回退到按钮中心", x = 198, y = 757 },
  }) do
    it(tc.name, function()
      local deps, calls = make_pointer_fake({
        view_width = 1280, view_height = 720,
        pointer_button = { x = 56, y = 12, w = 181, h = 44, world = tc.world },
      })
      assert.are.equal(0, smoke.run(deps, { tier = "pointer", timeout = 5 }))
      local click = calls.pointer_events[1]
      assert.are.equal("click", click.action)
      assert.are.same({ x = tc.x, y = tc.y }, click.points[1])
    end)
  end

  for _, action in ipairs({ "click", "drag" }) do
    it(action .. " 中断且驱动未能抬键时补发一次释放，保留失败结果", function()
      local deps, calls = make_pointer_fake({})
      local capture = deps.capture_split
      deps.capture_split = function(spec)
        if fake.has_arg(spec.argv, action) then
          return 1, dkjson.encode({ ok = false, held = true, reason = "LEFTUP 注入失败" }), ""
        end
        return capture(spec)
      end
      assert.are.equal(1, smoke.run(deps, { tier = "pointer", timeout = 3 }))
      local report = report_of(calls).pointer
      assert.are.equal("failed", report.status)
      assert.are.equal(action == "click" and 1 or 2, #calls.pointer_events)
      assert.are.equal("release", calls.pointer_events[#calls.pointer_events].action)
      assert.is_true(report.stop_ok)
    end)
  end

  it("按住期间采样抛错也释放鼠标并结束本轮试玩", function()
    local deps, calls, prod = make_pointer_fake({})
    local sleep = deps.sleep
    deps.sleep = function(ms)
      if prod.pointer_held then error("采样中断", 0) end
      sleep(ms)
    end
    assert.are.equal(1, smoke.run(deps, { tier = "pointer", timeout = 3 }))
    local report = report_of(calls).pointer
    assert.are.equal("采样中断", report.reason)
    assert.is_false(prod.pointer_held)
    assert.is_true(report.stop_ok)
  end)

  it("C1：POINTER_STATE_CODE 暴露倒计时剩余 tick、读取原生摇杆状态且不再依赖旧节点", function()
    local path = lfs.currentdir() .. "/tools/playtest_pointer.lua"
    local f = assert(io.open(path, "rb"))
    local body = f:read("a")
    f:close()
    assert.is_truthy(body:find("revive_remaining", 1, true))
    assert.is_nil(body:find("revive_mode_free_button", 1, true))
    assert.is_nil(body:find("revive_available_free", 1, true))
    assert.is_truthy(body:find("StarterGui", 1, true))
    assert.is_truthy(body:find("CoreGuiType", 1, true))
    assert.is_truthy(body:find("GetJoystickMoveVector", 1, true))
    assert.is_truthy(body:find("GetJoystickMoveLength", 1, true))
    assert.is_nil(body:find("joystick_move", 1, true))
  end)

  it("pointer_input.ps1 具备 Win32 SendInput 真实指针与窗口/视口枚举实现且无 CRLF/BOM", function()
    local path = lfs.currentdir() .. "/tools/pointer_input.ps1"
    local f = io.open(path, "rb")
    assert.is_not_nil(f, "缺少 tools/pointer_input.ps1")
    local body = f and f:read("a") or ""
    if f then f:close() end
    assert.is_nil(body:find("\r", 1, true))
    assert.is_false(body:sub(1, 3) == "\239\187\191")
    for _, token in ipairs({ "SendInput", "SetForegroundWindow", "EnumChildWindows", "GetWindowRect", "GetClientRect", "ClientToScreen", "IsIconic", "MOUSEEVENTF_ABSOLUTE", "MOUSEEVENTF_VIRTUALDESK" }) do
      assert.is_truthy(body:find(token, 1, true), "脚本缺少 " .. token)
    end
    for _, token in ipairs({ "SetProcessDPIAware", "SetProcessDpiAwarenessContext", "VpWidth", "VpHeight" }) do
      assert.is_truthy(body:find(token, 1, true), "脚本缺少 " .. token)
    end
    assert.is_nil(body:match("MoveNorm%b() | Out%-Null"), "MoveNorm 返回值不得丢弃")
    assert.is_nil(body:find("OnClicked", 1, true))
    assert.is_nil(body:find("Bootstrap.input", 1, true))
  end)
end)
