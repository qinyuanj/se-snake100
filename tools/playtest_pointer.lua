-- 桌面真实指针抽检：零 tools.* 依赖叶模块（探针、几何纯函数、Win32 SendInput 编排）。
local dkjson = require("dkjson")
local enc, ton, flr, abs = dkjson.encode, tonumber, math.floor, math.abs
local max, min, pi, str = math.max, math.min, math.pi, tostring

local M = {
  DEFAULT_BASIS = { right_x = -1, right_z = 0, look_x = 0, look_z = -1 },
  POLL_INTERVAL_MS = 250, TURN_SETTLE_MS = 450, RELEASE_SETTLE_MS = 350, RELEASE_CONFIRM_MS = 250,
}

local SKIP_SET = { CROSS_DESKTOP_UNREACHABLE = 1, VIRTUAL_DISPLAY_NO_SURFACE = 1,
  NO_CLIENT_WINDOW = 1, WINDOW_MINIMIZED = 1, ZERO_VIEWPORT = 1 }

-- 只读探针：优先 ConvertUIToScreenPosition，失败回退父链累加。
local POINTER_STATE_CODE = [[
local tn = tonumber
local v = require('client.gate.api').Bootstrap.view() or {}
local r, bn = game:GetService('Players').LocalPlayer.PlayerGui.EuiManager:GetRootNode(), {}
for _, n in ipairs(r:GetDescendants() or {}) do
  if type(n.Name) == 'string' then bn[n.Name] = n end
end
local function sf(f)
  local ok, x = pcall(f)
  if ok then return x end
end
local function pr(o, k) return o and sf(function() return o[k] end) end
local function sv(k) return sf(function() return game:GetService(k) end) end
local function xy(p)
  if not p then return 0, 0 end
  return tn(p.x or p.X or p.Width) or 0, tn(p.y or p.Y or p.Height) or 0
end
local function u2(p, dx, dz)
  local x, z = p and tn(p.x), p and tn(p.z)
  local l = x and z and math.sqrt(x * x + z * z) or 0
  return l > 1e-6 and x / l or dx, l > 1e-6 and z / l or dz
end
local u, c, wd, sg = sv('UserInputService'), sv('CameraService'), sv('World'), sv('StarterGui')
local cam = wd and wd.CurrentCamera
local function button_center(n)
  return u and sf(function()
    local w, h = xy(n.Size)
    local center = n:ConvertToWorldPosition(Vector2.New(w * 0.5, h * 0.5))
    return u:ConvertUIToScreenPosition(center)
  end)
end
local rw, rh = xy(r.Size)
local vw, vh = xy((c and c.ViewportSize) or (cam and cam.ViewportSize))
local function gm(n)
  if not n then return nil end
  local cx, cy, sx, sy, cur, vis = 0, 0, 1, 1, n, true
  for _ = 1, 64 do
    if not cur or cur == r then break end
    if pr(cur, 'Visible') ~= true then vis = false end
    local px, py = xy(pr(cur, 'Position'))
    local w, h = xy(pr(cur, 'Size'))
    local ax, ay = xy(pr(cur, 'Anchor'))
    local m, sc = cur == n and 0.5 or 0, pr(cur, 'Scale')
    cx = cx + (px - ax * w + w * m) * sx
    cy = cy + (py - ay * h + h * m) * sy
    sx, sy, cur = sx * (sc and tn(sc.x) or 1), sy * (sc and tn(sc.y) or 1), pr(cur, 'Parent')
  end
  local cv = vw > 0 and vh > 0 and button_center(n) or nil
  local ux, uy = xy(cv)
  return { cx = cx, cy = cy, w = (xy(n.Size)), visible = vis and cur == r and pr(r, 'Visible') == true,
    ui_fx = cv and ux / vw or nil, ui_fy = cv and uy / vh or nil }
end
local s
for _, it in ipairs(type(v.snakes) == 'table' and v.snakes or {}) do
  if v.local_entity_id ~= nil and it.entity_id == v.local_entity_id then s = it end
end
local jtype = Enums and Enums.CoreGuiType and Enums.CoreGuiType.Joystick
local joy_vis = sg and jtype and sf(function() return sg:GetCoreGuiEnabled(jtype) end) == true
local mv = u and sf(function() return u:GetJoystickMoveVector() end)
local ml = u and sf(function() return u:GetJoystickMoveLength() end)
local mvx, mvy = xy(mv)
local mlen = tn(ml) or 0
local jw = math.max(160, math.floor(math.min(rw, rh) * 0.18 + 0.5))
local joy = { cx = rw * 0.156, cy = rh * 0.182, w = jw, visible = joy_vis == true }
local lp, cf = v.local_player, cam and cam.CFrame
local rx, rz = u2(pr(cf, 'RightVector'), -1, 0)
local lx, lz = u2(pr(cf, 'LookVector'), 0, -1)
local mode = v.mode or (s and 'HUD' or (lp and lp.revive and 'ReviveWaiting' or 'SelectColor'))
return { root_w = rw, root_h = rh, vp_w = vw, vp_h = vh, mode = tostring(mode), has_snake = s ~= nil,
  heading_rad = s and tn(s.heading_rad), x_m = s and tn(s.x_m), y_m = s and tn(s.y_m),
  joystick = joy, joystick_vec = { x = mvx, y = mvy },
  joystick_len = mlen, color_button = gm(bn.color_3_button),
  open_board = gm(bn.btn_toggle_leaderboard), close_board = gm(bn.leaderboard_close),
  open_shop = gm(bn.btn_open_shop), close_shop = gm(bn.revive_shop_back_button),
  mine = gm(bn.leaderboard_self), cast = gm(bn.skill_cast_button),
  held_skill = s and s.held_skill, cast_enabled = pr(bn.skill_cast_button, 'TouchEnabled'),
  knob_dx = mvx * (jw * 0.5), knob_dy = mvy * (jw * 0.5),
  revive_remaining = lp and lp.revive and lp.revive.remaining_ticks,
  camera_basis = { right_x = rx, right_z = rz, look_x = lx, look_z = lz } }
]]

local function tbl(v) return type(v) == "table" and v or nil end
local function is_s(v) return type(v) == "string" end
local function num(v, d) return ton(v) or d end
local function rnd(v) return flr(v + 0.5) end
local function hypot(x, y) return math.sqrt(x * x + y * y) end
local function is_fin(v) return type(v) == "number" and v == v and abs(v) ~= math.huge end
local function dec(s, d, r) return { status = s, diagnostic = str(d), reason = str(r or d) } end
local function sc_ax(d, k) return type(d) == "number" and d or (tbl(d) and num(d[k], 1)) or 1 end
local function n_ax(v, b, sp) return max(0, min(65535, rnd((v - (b or 0)) * 65535 / (sp - 1)))) end

local function ok_node(n)
  return tbl(n) and n.exists ~= false and n.visible and is_fin(ton(n.cx)) and is_fin(ton(n.cy))
end

local function joy_vec_len(s)
  local v = tbl(s.joystick_vec)
  local l = ton(s.joystick_len)
  if v == nil and l == nil then return nil, nil, nil, false end
  return v and ton(v.x) or 0, v and ton(v.y) or 0, l, v ~= nil
end

local function knob_xy(s)
  local j = tbl(s.joystick)
  local sz = num(s.joystick_size, j and num(j.w, 120) or 120)
  local kx, ky = ton(s.knob_dx or s.knob_offset_x), ton(s.knob_dy or s.knob_offset_y)
  if kx ~= nil and ky ~= nil then return kx, ky, sz end
  local vx, vy, _, has_vec = joy_vec_len(s)
  if has_vec then return vx * (sz * 0.5), vy * (sz * 0.5), sz end
  return nil, nil, sz
end

local function is_released_sample(s, tol, vec_tol)
  local vx, vy, len, has_vec = joy_vec_len(s)
  local kx, ky = ton(s.knob_dx or s.knob_offset_x), ton(s.knob_dy or s.knob_offset_y)
  local has_any = false
  if len ~= nil then
    has_any = true
    if abs(len) > tol then return false, "未回中" end
  end
  if has_vec then
    has_any = true
    if hypot(vx, vy) > vec_tol then return false, "未回中" end
  end
  if kx ~= nil and ky ~= nil then
    has_any = true
    if hypot(kx, ky) > tol then return false, "未回中" end
  end
  if not has_any then return false, "缺圆点" end
  return true
end

-- 几何与判定纯函数（17 项公开导出）。
function M.wrap_angle(a)
  if not is_fin(a) then return nil end
  local r = ((a + pi) % (2 * pi)) - pi
  return r == -pi and a > 0 and pi or r
end

function M.signed_angle_diff(a, b) return is_fin(a) and is_fin(b) and M.wrap_angle(b - a) or nil end
function M.ui_to_viewport(ux, uy, g) return ux * (g.vp_w / g.root_w), (g.root_h - uy) * (g.vp_h / g.root_h) end
function M.viewport_to_screen(vx, vy, r, d)
  return (r.left or 0) + vx * sc_ax(d, "x"), (r.top or 0) + vy * sc_ax(d, "y")
end

function M.ui_to_screen(ux, uy, g)
  local vx, vy = M.ui_to_viewport(ux, uy, g)
  local r = g.viewport_screen
  local sx = ton(g.dpi_scale_x) or (r.width and g.vp_w and r.width / g.vp_w) or 1
  local sy = ton(g.dpi_scale_y) or (r.height and g.vp_h and r.height / g.vp_h) or 1
  return (r.left or 0) + vx * sx, (r.top or 0) + vy * sy
end
function M.ui_to_screen_point(ux, uy, g, n)
  local fx, fy = tbl(n) and ton(n.ui_fx), tbl(n) and ton(n.ui_fy)
  if fx and fy then
    local r = g.viewport_screen or {}
    return num(r.left, 0) + fx * num(r.width, 0), num(r.top, 0) + fy * num(r.height, 0)
  end
  return M.ui_to_screen(ux, uy, g)
end

function M.screen_to_sendinput(sx, sy, vs)
  return n_ax(sx, vs.left, max(2, num(vs.width, 1))), n_ax(sy, vs.top, max(2, num(vs.height, 1)))
end
function M.sendinput_path(pts, vs)
  local out = {}
  for i, p in ipairs(pts or {}) do
    local x, y = M.screen_to_sendinput(p.x, p.y, vs)
    out[i] = { x = x, y = y }
  end
  return out
end

function M.build_drag_path(cx, cy, rad, dx, dy, o)
  o = o or {}
  local l, dist = hypot(dx, dy), num(o.distance, rad * num(o.distance_factor, 0.7))
  local ux, uy = l > 1e-9 and dx / l or 1, l > 1e-9 and dy / l or 0
  local sx, sy = cx + num(o.start_offset_x, 0), cy + num(o.start_offset_y, 0)
  local n, pts = max(1, flr(num(o.steps, 10))), {}
  for i = 0, n do
    local f = dist * (i / n)
    pts[#pts + 1] = { x = sx + ux * f, y = sy + uy * f }
  end
  return pts
end

local function joy_m(j)
  local w = num(j.size or j.w, 120)
  local cx = ton(j.cx) or (j.x ~= nil and ton(j.x) + w * 0.5) or 0
  return cx, ton(j.cy) or (j.y ~= nil and ton(j.y) + w * 0.5) or 0, w * 0.5
end
function M.orthogonal_drag_paths(j, o)
  local cx, cy, r = joy_m(j)
  return { right = M.build_drag_path(cx, cy, r, 1, 0, o), up = M.build_drag_path(cx, cy, r, 0, 1, o) }
end
function M.alternate_drag_path(j, dx, dy, o)
  local cx, cy, r = joy_m(j)
  local m = { start_offset_x = -0.25 * r, start_offset_y = 0.2 * r, distance = 0.5 * r }
  for k, v in pairs(o or {}) do m[k] = v end
  return M.build_drag_path(cx, cy, r, dx or 1, dy or 0, m)
end

function M.expected_drag_heading(dx, dy, basis)
  local b = basis or M.DEFAULT_BASIS
  local wx = num(b.right_x, -1) * dx + num(b.look_x, 0) * dy
  local wz = num(b.right_z, 0) * dx + num(b.look_z, -1) * dy
  return math.atan(wz, wx), wx, wz
end
function M.evaluate_drag_turn(bh, ah, dx, dy, basis, o)
  if not is_fin(bh) or not is_fin(ah) then return false, { reason = "缺朝向" } end
  o = o or {}
  local mt, me = num(o.min_turn_rad, 0.2), num(o.max_final_error_rad, 0.75)
  local eh, ad = M.expected_drag_heading(dx, dy, basis), M.signed_angle_diff
  local d, eb, ea = ad(bh, ah), abs(ad(bh, eh)), abs(ad(ah, eh))
  local ok = ea <= me and (abs(d) >= mt or (eb <= me and ea <= eb + 0.03))
  return ok, { signed_diff = d, expected_heading = eh, error_after = ea }
end

function M.check_release_centering(a, b, o)
  if not tbl(a) or not tbl(b) then return false, "缺采样" end
  o = o or {}
  local _, _, sz = knob_xy(a)
  local tol = num(o.knob_tolerance_ui, max(2, (sz > 0 and sz or num(o.joystick_size, 120)) * 0.04))
  local vec_tol = num(o.vec_tolerance, 0.05)
  local ok_a, err_a = is_released_sample(a, tol, vec_tol)
  if not ok_a then return false, err_a end
  local ok_b, err_b = is_released_sample(b, tol, vec_tol)
  if not ok_b then return false, err_b end
  local ha, hb = ton(a.heading_rad), ton(b.heading_rad)
  if not (ha and hb) then return false, "缺朝向" end
  if abs(M.signed_angle_diff(ha, hb)) > num(o.heading_still_rad, 0.04) then return false, "未稳" end
  return true
end
function M.is_revive_joystick_hidden(st)
  local j = tbl(st) and st.mode == "ReviveWaiting" and tbl(st.joystick) or nil
  return j ~= nil and j.visible == false
end
local function judge_held_drag(held, dx, dy, basis, o)
  local j = tbl(held) and tbl(held.joystick)
  if not (j and j.visible) then return false, { reason = "未显示" } end
  local kx, ky, sz = knob_xy(held)
  local off = kx and ky and hypot(kx, ky) or 0
  local vx, vy, len, has_vec = joy_vec_len(held)
  local vec_mag = has_vec and hypot(vx, vy) or 0
  local active = (len ~= nil and len > 0)
    or vec_mag >= num(o.min_vec_mag, 0.05)
    or off >= num(o.min_knob_offset_ui, max(2, sz * 0.03))
  if not active then return false, { reason = "未响应" } end
  return M.evaluate_drag_turn(ton(o.before_heading) or ton(held.heading_before_rad),
    ton(held.heading_rad), dx, dy, basis, o)
end
function M.judge_revive_drag(rv, held, dx, dy, basis, o)
  if not M.is_revive_joystick_hidden(rv) then return false, { reason = "未隐藏" } end
  return judge_held_drag(held, dx, dy, basis, o or {})
end

function M.evaluate_probe(p, ec, stderr)
  if not tbl(p) then
    local s = is_s(p) and (p .. " " .. str(stderr or "")) or ""
    for c in pairs(SKIP_SET) do
      if s:find(c, 1, true) then return dec("skipped", c, p) end
    end
    return dec("failed", "PROBE_INVALID_JSON", "非法probe")
  end
  local code = is_s(p.code) and p.code or is_s(p.diagnostic) and p.diagnostic
  local msg = p.reason or p.error or stderr
  if code and SKIP_SET[code] then return dec("skipped", code, msg or code) end
  if type(ec) == "number" and ec ~= 0 then return dec("failed", code or "PROBE_NONZERO_EXIT", msg or "非零") end
  if p.ok ~= true then return dec("failed", code or "POINTER_SCRIPT_ERROR", msg or "ok~=true") end
  local vp = tbl(p.viewport_screen)
  local skip = (p.minimized or p.is_iconic) and "WINDOW_MINIMIZED"
    or (p.visible == false and "NO_CLIENT_WINDOW")
    or ((not vp or num(vp.width, 0) <= 0 or num(vp.height, 0) <= 0) and "ZERO_VIEWPORT")
  if skip then return dec("skipped", skip, p.reason or skip) end
  vp.left, vp.top = num(vp.left, 0), num(vp.top, 0)
  local vs = tbl(p.virtual_screen)
  if not vs or num(vs.width, 0) <= 0 then vs = { left = 0, top = 0, width = 65535, height = 65535 } end
  return { status = "ready", viewport = vp, virtual_screen = vs, hwnd = ton(p.hwnd), probe = p }
end

local function matches_editor(entry, status, selector)
  if status.map_id and status.map_id ~= "" then
    if entry.map_id ~= status.map_id then return false end
  elseif status.map_name and status.map_name ~= "" and entry.map_name ~= status.map_name then
    return false
  end
  return not selector or selector == str(entry.pid) or selector == str(entry.http_port) or selector == entry.map_name
end

local function probe_editor(d, host, status, pwsh, ps1)
  local list, err = host.list_editor_instances()
  if not list or not tbl(list.instances) then
    return dec("failed", "TARGET_INSTANCE_LIST_FAILED", err or "编辑器实例列表无效")
  end
  local selector = d.editor_instance and str(d.editor_instance)
  local target_pid
  for _, entry in ipairs(list.instances) do
    local pid = tbl(entry) and math.tointeger(entry.pid)
    if pid and pid > 0 and matches_editor(entry, status, selector) then
      if target_pid and target_pid ~= pid then
        return dec("failed", "TARGET_INSTANCE_AMBIGUOUS", "多个实例匹配，请用 --editor-instance 指定端口或 PID")
      end
      target_pid = pid
    end
  end
  if not target_pid then return dec("failed", "TARGET_INSTANCE_UNRESOLVED", "找不到当前地图对应的编辑器实例") end

  local code, out, stderr = d.capture_split({
    argv = { pwsh, "-NoProfile", "-File", ps1, "probe", "-TargetPid", str(target_pid) },
  })
  local result = M.evaluate_probe(is_s(out) and host.decode_json(out) or out, code, stderr)
  if result.status ~= "ready" then return result end
  if ton(result.probe.pid) ~= target_pid then
    return dec("failed", "TARGET_PROCESS_MISMATCH", "窗口 PID 与目标编辑器 PID 不符")
  end
  local hwnd = math.tointeger(result.hwnd)
  if not hwnd or hwnd <= 0 then return dec("failed", "TARGET_WINDOW_INVALID", "目标窗口句柄无效") end
  result.pid, result.hwnd = target_pid, hwnd
  return result
end

function M.run(d, opts, host, ctx)
  opts = opts or {}
  local rep, ts, aw = ctx.report, num(opts.timeout, num(ctx.timeout, 120)), opts.allow_warnings == true
  local pr = { status = "running", steps = {} }
  rep.pointer = pr
  local ps1 = str(d.repo_root or "."):gsub("\\", "/"):gsub("/+$", "") .. "/tools/pointer_input.ps1"

  local ok_pw, pwsh = pcall(d.locate_pwsh)
  local dr = dec("skipped", "PWSH_UNAVAILABLE", "找不到 pwsh")
  if ok_pw and is_s(pwsh) and pwsh ~= "" then
    dr = probe_editor(d, host, ctx.initial, pwsh, ps1)
  end
  if dr.status ~= "ready" then
    pr.status, pr.diagnostic, pr.reason = dr.status, dr.diagnostic, dr.reason
    if dr.status == "skipped" then
      rep.status, rep.skipped = "skipped", true
      return 0
    end
    rep.failed = max(rep.failed, 1)
    return 1
  end

  d.editor_instance = str(dr.pid)
  local exe, exec, logs, held_m = ctx.exe, host.exec_client, host.check_logs, false
  local function is_hud(s) return s.mode == "HUD" and s.has_snake == true end
  local function send_gm(body)
    local code = "local ok, err = require('client.gate.api').Bootstrap.send_gm({ action = "
      .. body .. " })\nreturn { sent = ok == true, err = err }"
    local r = exec(d, exe, code)
    return tbl(r) ~= nil and r.sent == true
  end

  local function call_ext(act, pts, no_rel)
    local a = { pwsh, "-NoProfile", "-File", ps1, act, "-Hwnd", str(dr.hwnd), "-TargetPid", str(dr.pid) }
    if pts then
      local px = {}
      for i, p in ipairs(pts) do px[i] = { x = rnd(p.x), y = rnd(p.y) } end
      a[#a + 1], a[#a + 2] = "-PointsJson", enc(px)
      a[#a + 1], a[#a + 2] = "-NormPointsJson", enc(M.sendinput_path(px, dr.virtual_screen))
    end
    if no_rel then a[#a + 1] = "-NoRelease" end
    local code, out = d.capture_split({ argv = a })
    local res = is_s(out) and host.decode_json(out) or nil
    if code == 0 and tbl(res) and res.ok == true then return true end
    if tbl(res) and res.held == true then held_m = true end
    return false, tbl(res) and (res.code or res.reason)
  end

  local function rel_mouse()
    if not held_m then return true end
    local ok = call_ext("release")
    if ok then held_m = false end
    return ok
  end

  local function poll_st(pred)
    return host.poll_until(pred and ts or 0, M.POLL_INTERVAL_MS, d, function()
      local st = exec(d, exe, POINTER_STATE_CODE)
      return tbl(st) ~= nil and (not pred or pred(st)), st
    end)
  end

  local function mark(name, ok, det)
    local step = { ok = ok == true, detail = tbl(det) }
    if not step.ok then
      step.reason = is_s(det) and det or (step.detail and step.detail.reason)
    end
    pr.steps[name] = step
    if step.ok then
      rep.passed = rep.passed + 1
    else
      rep.failed = rep.failed + 1
    end
    return step.ok
  end

  local function to_scr(ux, uy, st, node)
    local p = dr.probe
    local g = { root_w = st.root_w, root_h = st.root_h, vp_w = st.vp_w, vp_h = st.vp_h,
      viewport_screen = dr.viewport, dpi_scale_x = st.dpi_scale_x or p.dpi_scale_x,
      dpi_scale_y = st.dpi_scale_y or p.dpi_scale_y }
    local sx, sy = M.ui_to_screen_point(ux, uy, g, node)
    return { x = sx, y = sy }
  end

  local function inward_dir(st, dx, dy)
    local _, wx, wz = M.expected_drag_heading(dx, dy, st.camera_basis)
    if st.x_m and st.y_m and st.x_m * wx + st.y_m * wz > 0 then
      return -dx, -dy
    end
    return dx, dy
  end

  local function in_board(state)
    return is_hud(state) and ok_node(state.mine) and ok_node(state.close_board) and ok_node(state.joystick)
  end

  local function in_shop(state)
    return is_hud(state) and ok_node(state.close_shop) and not ok_node(state.mine) and ok_node(state.joystick)
  end

  local function click_node(state, node)
    if not ok_node(node) then return false, "目标不可见" end
    return call_ext("click", { to_scr(node.cx, node.cy, state, node) })
  end

  local function cast(action, in_overlay)
    if not send_gm("'skill.grant', skill = 'DisguiseMine'") then return false end
    local ready = poll_st(function(state)
      return in_overlay(state) and state.held_skill == "DisguiseMine" and ok_node(state.cast) and state.cast_enabled
    end)
    if not ready then return false end
    local sent
    if action == "space" then sent = call_ext("space") else sent = click_node(ready, ready.cast) end
    return sent and poll_st(function(state)
      return in_overlay(state) and not state.held_skill and not ok_node(state.cast)
    end) ~= nil
  end

  local function run_drag(axis_x, axis_y, revive, in_overlay)
    local before = poll_st() or {}
    local dx, dy = inward_dir(before, axis_x, axis_y)
    local direction
    if dx ~= 0 then
      direction = dx > 0 and "right" or "left"
    else
      direction = dy > 0 and "up" or "down"
    end
    local prefix = in_overlay == in_shop and "shop_" or ""
    local turn = revive and "alternate_drag" or prefix .. "turn_" .. direction
    local release = revive and "revive_release" or prefix .. "release_" .. direction
    if not ok_node(before.joystick) then return mark(turn, false, "缺摇杆") end
    if before.heading_rad == nil then return mark(turn, false, "缺朝向") end

    local path
    if revive then
      path = M.alternate_drag_path(before.joystick, dx, dy)
    else
      local cx, cy, radius = joy_m(before.joystick)
      path = M.build_drag_path(cx, cy, radius, dx, dy)
    end
    local pts = {}
    for i, p in ipairs(path) do pts[i] = to_scr(p.x, p.y, before) end
    local dragged, drag_err = call_ext("drag", pts, true)
    if not dragged then return mark(turn, false, drag_err or "拖拽失败") end
    held_m = true
    d.sleep(M.TURN_SETTLE_MS)
    local held = poll_st()
    if in_overlay and not (held and in_overlay(held)) then return mark(turn, false, "拖拽时浮层或摇杆消失") end
    local basis = (held or before).camera_basis
    local options = { before_heading = before.heading_rad }
    local turned, info
    if revive then
      turned, info = M.judge_revive_drag(revive, held, dx, dy, basis, options)
    else
      turned, info = judge_held_drag(held, dx, dy, basis, options)
    end
    if not mark(turn, turned, info) then return false end
    if not rel_mouse() then return mark(release, false, "抬起失败") end
    d.sleep(M.RELEASE_SETTLE_MS)
    local first = poll_st()
    d.sleep(M.RELEASE_CONFIRM_MS)
    local second = poll_st()
    return mark(release, M.check_release_centering(first, second))
  end

  local sid, started, start_err = host.start_session(d, exe, opts, ctx.initial, ts)
  if sid then rep.play_session, pr.play_session = sid, sid end

  local function run_steps()
    if start_err then return 1, start_err end
    if not logs(d, exe, sid, aw, rep) then return 1, "启动日志失败" end
    if not host.check_studio_mode(d, exe, pr) then
      return 1, "Studio 运行模式校验失败"
    end
    local s0 = poll_st()
    local cb, ent, click_err = s0 and s0.color_button
    if ok_node(cb) then
      local clicked
      clicked, click_err = call_ext("click", { to_scr(cb.cx, cb.cy, s0, cb) })
      if clicked then ent = poll_st(is_hud) end
    end
    if not mark("color_click", ent ~= nil, click_err) then return 1 end
    pr.immortal_sent = send_gm("'immortal.on', value = 120")
    if not mark("immortal_preset", pr.immortal_sent) then return 1 end
    if not run_drag(1, 0) then return 1 end
    local battle = poll_st(is_hud)
    if not mark("open_board", battle and click_node(battle, battle.open_board) and poll_st(in_board) ~= nil) then return 1 end
    if not run_drag(0, 1, nil, in_board) then return 1 end
    if not mark("cast_click", cast("click", in_board)) or not mark("cast_space", cast("space", in_board)) then return 1 end
    local opened = poll_st(in_board)
    if not mark("close_board", opened and click_node(opened, opened.close_board) and poll_st(function(state)
      return is_hud(state) and ok_node(state.open_board) and not ok_node(state.mine)
    end) ~= nil) then return 1 end
    battle = poll_st(is_hud)
    if not mark("open_shop", battle and click_node(battle, battle.open_shop) and poll_st(in_shop) ~= nil) then return 1 end
    if not run_drag(1, 0, nil, in_shop) or not mark("shop_cast_click", cast("click", in_shop)) then return 1 end
    opened = poll_st(in_shop)
    if not mark("close_shop", opened and click_node(opened, opened.close_shop) and poll_st(function(state)
      return is_hud(state) and ok_node(state.open_shop) and not ok_node(state.close_shop)
    end) ~= nil) then return 1 end
    local rev
    if send_gm("'quick.kill'") then rev = poll_st(M.is_revive_joystick_hidden) end
    if not mark("revive_hidden", rev ~= nil) then return 1 end
    if not mark("revive_return", poll_st(is_hud) ~= nil) then return 1 end
    pr.revive_immortal_sent = send_gm("'immortal.on', value = 120")
    if not mark("revive_immortal", pr.revive_immortal_sent, "immortal.on 发送失败") then return 1 end
    return run_drag(1, 0, rev) and 0 or 1
  end

  local ran, code, reason = pcall(run_steps)
  local rok = rel_mouse()
  if not ran then code, reason = 1, str(code) end
  if not rok then pr.release_ok = false end
  if reason then pr.reason = reason end
  if sid then pr.final_logs_ok = logs(d, exe, sid, aw, rep) end
  if started then pr.stop_ok = host.stop_play(d, exe, ts, sid) end
  if (sid and not pr.final_logs_ok) or not rok or (started and not pr.stop_ok) then code = 1 end
  if code ~= 0 then rep.failed = max(rep.failed, 1) end
  pr.status = code == 0 and "passed" or "failed"
  return code
end

return M
