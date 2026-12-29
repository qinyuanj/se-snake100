-- 地面拾取物与伪装地雷的姿态矩阵合成、55° 投影包络归一化与 60Hz 零分配动效计算。
local VisualConfig = require("client.arena_view.visual_config")

local PickupPose = {}

local TWO_PI = math.pi * 2
local DEG_TO_RAD = math.pi / 180
local SIN55 = math.sin(55 * DEG_TO_RAD)
local COS55 = math.cos(55 * DEG_TO_RAD)
local SUM55 = SIN55 + COS55
local cos, sin, abs, sqrt, max = math.cos, math.sin, math.abs, math.sqrt, math.max

local MOTION = VisualConfig.PICKUP_MOTION
local CALIBRATION = VisualConfig.PICKUP_CALIBRATION
local HALO = VisualConfig.PICKUP_HALO

local YAW_SPEED = MOTION.YAW_SPEED_RAD_S
local BOB_OMEGA = MOTION.BOB_OMEGA_RAD_S
local BOB_AMP = MOTION.BOB_AMPLITUDE_M
local HOVER_CLEAR = MOTION.HOVER_CENTER_CLEARANCE_M
local GOLDEN_RATIO = MOTION.PHASE_GOLDEN_RATIO

---@param sx number
---@param sy number
---@param sz number
---@param target_d number
---@param max_dim_ratio number?
---@return number
function PickupPose.compute_proj55_scale(sx, sy, sz, target_d, max_dim_ratio)
  local ratio = (type(max_dim_ratio) == "number" and max_dim_ratio > 0) and max_dim_ratio
    or MOTION.NORMALIZATION_MAX_DIM_RATIO
  local dxz = sqrt((sx * sx + sz * sz) * 0.5)
  local h55 = (dxz * SIN55 + sy * COS55) / SUM55
  local d55 = sqrt(dxz * h55)
  local max_dim = max(sx, sy, sz)
  local denom = max(d55, max_dim / ratio)
  if denom <= 0 then return 1 end
  return target_d / denom
end

---@param hx number
---@param hy number
---@param hz number
---@param pitch_rad number
---@param roll_rad number
---@return number
function PickupPose.rotated_half_y(hx, hy, hz, pitch_rad, roll_rad)
  local cp, sp = cos(pitch_rad), sin(pitch_rad)
  local cr, sr = cos(roll_rad), sin(roll_rad)
  return abs(cp * sr) * hx + abs(cp * cr) * hy + abs(sp) * hz
end

---@param entity_id integer?
---@return number
function PickupPose.phase_for_entity(entity_id)
  if type(entity_id) ~= "number" or entity_id ~= entity_id or entity_id == math.huge or entity_id == -math.huge then
    return 0
  end
  return ((entity_id * GOLDEN_RATIO) % 1) * TWO_PI
end

-- 仅对地面拾取物与放置态伪装地雷返回不可变校准表引用，避免误伤已部署炮台与头顶技能。
---@param kind string?
---@param appearance_key string?
---@return table?
function PickupPose.resolve_calibration(kind, appearance_key)
  if kind ~= "Pickup" and kind ~= "DisguiseMine" then return nil end
  if type(appearance_key) ~= "string" then return nil end
  return CALIBRATION[appearance_key]
end

-- 解析地面轻量辨识光环参数（纯标量/只读引用，零表分配）：
-- 仅对属性球与技能类地面拾取物生效；食物、放置态伪装地雷、已部署炮台与头顶技能均返回 nil。
---@param kind string?
---@param appearance_key string?
---@return string?, number?, table?, number?, number?, number?
function PickupPose.resolve_halo(kind, appearance_key)
  if HALO == nil or kind ~= "Pickup" then return nil end
  local cal = PickupPose.resolve_calibration(kind, appearance_key)
  if cal == nil or cal.tier == "food" then return nil end
  local color = HALO.colors[appearance_key] or HALO.colors[cal.tier]
  if color == nil then return nil end
  return HALO.mesh_id, cal.target_diameter_m * HALO.diameter_ratio, color, HALO.height_m, HALO.thickness_m, HALO.alpha
end

-- 纯标量 12 返回值合成 Translate(anchor) * RotY(yaw) * RotX(pitch) * RotZ(roll) * Translate(-pivot)。
---@param ax number
---@param ay number
---@param az number
---@param yaw_rad number
---@param cp number
---@param sp number
---@param cr number
---@param sr number
---@param px number
---@param py number
---@param pz number
---@return number, number, number, number, number, number, number, number, number, number, number, number
function PickupPose.compose_cframe_components(ax, ay, az, yaw_rad, cp, sp, cr, sr, px, py, pz)
  local cy, sy = cos(yaw_rad), sin(yaw_rad)
  local r00 = cy * cr + sy * sp * sr
  local r01 = -cy * sr + sy * sp * cr
  local r02 = sy * cp
  local r10 = cp * sr
  local r11 = cp * cr
  local r12 = -sp
  local r20 = -sy * cr + cy * sp * sr
  local r21 = sy * sr + cy * sp * cr
  local r22 = cy * cp
  local tx = ax - (r00 * px + r01 * py + r02 * pz)
  local ty = ay - (r10 * px + r11 * py + r12 * pz)
  local tz = az - (r20 * px + r21 * py + r22 * pz)
  return tx, ty, tz, r00, r01, r02, r10, r11, r12, r20, r21, r22
end

-- 60Hz 热路径入口：返回 12 个标量供 CFrame.New 直接构造，零表分配且枢轴随 scale 线性联动。
---@param time_s number
---@param entity_id integer?
---@param x_m number
---@param z_m number
---@param cal table
---@param meters_to_units number?
---@return number, number, number, number, number, number, number, number, number, number, number, number
function PickupPose.evaluate_motion(time_s, entity_id, x_m, z_m, cal, meters_to_units)
  local us = (type(meters_to_units) == "number" and meters_to_units > 0) and meters_to_units or 1
  local phase = PickupPose.phase_for_entity(entity_id)
  local yaw = time_s * YAW_SPEED + phase
  local hover = HOVER_CLEAR + BOB_AMP * sin(time_s * BOB_OMEGA + phase)
  local sc = cal.scale * us
  local ay = hover * us + cal.half_y * sc
  return PickupPose.compose_cframe_components(
    x_m * us, ay, z_m * us, yaw,
    cal.cp, cal.sp, cal.cr, cal.sr,
    cal.pivot_x * sc, cal.pivot_y * sc, cal.pivot_z * sc
  )
end

-- 计算静态波谷时的几何底部最小高度（米），用于不变量校验与测试断言。
---@param cal table
---@return number
function PickupPose.trough_clearance_m(cal)
  if cal == nil then return 0 end
  return HOVER_CLEAR - BOB_AMP
end

-- 启动一次性逐分量等价自验证：确认 12 参 CFrame.New 在当前宿主可用且误差小于 1e-5。
---@param cframe_lib table?
---@return boolean
function PickupPose.verify_cframe12_fastpath(cframe_lib)
  if type(cframe_lib) ~= "table" or type(cframe_lib.New) ~= "function" then return false end
  local yaw, pitch, roll = 0.65, 0.26, -0.21
  local tx, ty, tz, r00, r01, r02, r10, r11, r12, r20, r21, r22 = PickupPose.compose_cframe_components(
    3.5, 1.25, -2.0, yaw, cos(pitch), sin(pitch), cos(roll), sin(roll), 0.1, 0.5, -0.15
  )
  local ok, cf = pcall(cframe_lib.New, tx, ty, tz, r00, r01, r02, r10, r11, r12, r20, r21, r22)
  if not ok or cf == nil or type(cf.GetComponents) ~= "function" then return false end
  local ok_g, x, y, z, a00, a01, a02, a10, a11, a12, a20, a21, a22 = pcall(cf.GetComponents, cf)
  if not ok_g or type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number"
    or type(a00) ~= "number" or type(a01) ~= "number" or type(a02) ~= "number"
    or type(a10) ~= "number" or type(a11) ~= "number" or type(a12) ~= "number"
    or type(a20) ~= "number" or type(a21) ~= "number" or type(a22) ~= "number"
  then
    return false
  end
  local diff = max(
    abs(x - tx), abs(y - ty), abs(z - tz),
    abs(a00 - r00), abs(a01 - r01), abs(a02 - r02),
    abs(a10 - r10), abs(a11 - r11), abs(a12 - r12),
    abs(a20 - r20), abs(a21 - r21), abs(a22 - r22)
  )
  return diff < 1e-5
end

return PickupPose
