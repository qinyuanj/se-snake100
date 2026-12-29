-- 客户端视觉反馈资产映射入口：资源 ID 只允许出现在此配置层，内核与协议保持零资源依赖。
local Kernel = require("common.arena_rules.api")
local TICK_RATE, freeze = Kernel.Config.TICK_RATE, Kernel.freeze
local BASE_DIAMETER_M = Kernel.Config.SNAKE.BASE_DIAMETER_M

local function rgb(r, g, b)
  return { r = r, g = g, b = b }
end

local function uri_map(prefix, ids)
  local out = {}
  for key, id in pairs(ids) do out[key] = prefix .. id end
  return out
end

local function build_palette(rows)
  local out = {}
  for i = 1, #rows do
    local r = rows[i]
    out[i] = { index = i, name = r[1], rgb = rgb(r[2], r[3], r[4]) }
  end
  return out
end

local function build_mesh_specs(rows)
  local specs = {}
  for i = 1, #rows do
    local r = rows[i]
    specs["official://mesh/" .. r[1]] = {
      size = { x = r[2], y = r[3], z = r[4] },
      skin = "official://skin/" .. r[1] .. "_0",
      pivot = r[5],
      tint1 = rgb(r[6], r[7], r[8]),
    }
  end
  return specs
end

local function app(shape, diameter_m, color, alpha, tint_color, material_key, center_height_m, ground_m)
  local height_m = center_height_m
  if height_m == nil and diameter_m ~= nil then height_m = diameter_m / 2 end
  return {
    shape = shape, diameter_m = diameter_m, center_height_m = height_m, ground_m = ground_m,
    color = color, alpha = alpha, tint_color = tint_color, material_key = material_key,
  }
end

local function food_appearance(color, material_key)
  return app("sphere", BASE_DIAMETER_M, color, 1, nil, material_key, nil, 0)
end

local DEG_TO_RAD = math.pi / 180
local SIN55, COS55 = math.sin(55 * DEG_TO_RAD), math.cos(55 * DEG_TO_RAD)
local SUM55 = SIN55 + COS55

-- 地面拾取物与放置态伪装地雷的统一悬空浮动与自转参数（2026-12 SE 实机原型定标）。
local PICKUP_MOTION = {
  YAW_SPEED_DEG_S = 90,
  YAW_SPEED_RAD_S = 90 * DEG_TO_RAD,
  BOB_PERIOD_S = 2.0,
  BOB_OMEGA_RAD_S = math.pi,
  BOB_AMPLITUDE_M = 0.10,
  HOVER_CENTER_CLEARANCE_M = 0.24,
  PHASE_GOLDEN_RATIO = 0.6180339887498949,
  NORMALIZATION_MAX_DIM_RATIO = 1.35,
  -- 2026-12 移动端 6.1" 实机标定：拉大三档梯度（1.15/1.35/1.55 m），避开 2 m 密集簇 1.45x 穿模临界。
  TIER_DIAMETERS_M = { food = 1.15, stat = 1.35, skill = 1.55 },
}

-- 地面拾取物轻量辨识光环配置：仅作用于属性球与技能道具；食物与放置态 DisguiseMine 均不加环以维持零穿帮。
local PICKUP_HALO = {
  mesh_id = "official://mesh/59269",
  height_m = 0.04,
  thickness_m = 0.04,
  diameter_ratio = 1.18,
  alpha = 0.65,
  colors = {
    SpeedPickup = rgb(64, 176, 255),
    SizePickup = rgb(80, 230, 128),
    MagnetPickup = rgb(190, 130, 255),
    skill = rgb(255, 214, 70),
  },
}

local function build_pickup_calibration(rows)
  local cal = {}
  local max_ratio = PICKUP_MOTION.NORMALIZATION_MAX_DIM_RATIO
  local tiers = PICKUP_MOTION.TIER_DIAMETERS_M
  for i = 1, #rows do
    local r = rows[i]
    local sx, sy, sz = r[4], r[5], r[6]
    local target_d = tiers[r[3]]
    local dxz = math.sqrt((sx * sx + sz * sz) * 0.5)
    local h55 = (dxz * SIN55 + sy * COS55) / SUM55
    local d55 = math.sqrt(dxz * h55)
    local denom = math.max(d55, math.max(sx, sy, sz) / max_ratio)
    local scale = target_d / denom
    local pitch_rad, roll_rad = r[7] * DEG_TO_RAD, r[8] * DEG_TO_RAD
    local cp, sp = math.cos(pitch_rad), math.sin(pitch_rad)
    local cr, sr = math.cos(roll_rad), math.sin(roll_rad)
    -- 倾斜后几何体心到底面的保守半高（Scale=1），运行期按 scale 线性联动保证波谷不穿地。
    local half_y = math.abs(cp * sr) * (sx * 0.5) + math.abs(cp * cr) * (sy * 0.5) + math.abs(sp) * (sz * 0.5)
    cal[r[1]] = {
      mesh_id = "official://mesh/" .. r[2],
      tier = r[3],
      target_diameter_m = target_d,
      raw_size = { x = sx, y = sy, z = sz },
      scale = scale,
      pitch_deg = r[7],
      roll_deg = r[8],
      cp = cp,
      sp = sp,
      cr = cr,
      sr = sr,
      pivot_x = r[9],
      pivot_y = r[10],
      pivot_z = r[11],
      half_y = half_y,
      animated = true,
    }
  end
  -- 伪装地雷与 Food5 共享同一份只读校准条目，杜绝尺寸、高度或动效穿帮。
  cal.DisguiseMine = cal.Food5
  return cal
end

-- 仅表现层瞬态脉冲时长；权威飞行、持续、冷却与攻击间隔必须来自 Kernel.Config 或服务端事件。
local VISUAL_PULSE_TICKS = assert(math.tointeger(0.2 * TICK_RATE))

local VisualConfig = {
  PALETTE = build_palette({
    { "草莓红", 230, 57, 70 }, { "橘子橙", 247, 127, 0 }, { "柠檬黄", 252, 191, 73 },
    { "青柠绿", 138, 201, 38 }, { "薄荷绿", 42, 157, 143 }, { "湖水青", 0, 180, 216 },
    { "海盐蓝", 39, 125, 161 }, { "宝石蓝", 67, 97, 238 }, { "葡萄紫", 114, 9, 183 },
    { "莓果紫红", 181, 23, 158 }, { "樱花粉", 241, 91, 181 }, { "焦糖棕", 156, 102, 68 },
  }),
  -- 官方基础几何占位模型；缺省映射或资源不可用时的安全回退。
  SHAPES = {
    sphere = { mesh = "official://mesh/54402" }, disc = { mesh = "official://mesh/90003" },
    cube = { mesh = "official://mesh/90002" }, cylinder = { mesh = "official://mesh/90003" },
    ring = { mesh = "official://mesh/59269" }, trail = { mesh = "official://mesh/54402" },
    line = { mesh = "official://mesh/54402" },
  },
  -- SE 2026-12-22 实机测量：Scale=1 时 Size 为完整包围盒尺寸（米）；tint1 为 SetRenderMeshWithDefaultSkin 的槽 1 默认色。
  -- 原生染色约束（ADR-0004）：创建后只写 ModelColor1 立即生效；写 ModelColor2~4 会触发默认皮肤重载并把槽 1 重置回默认色。
  MESH_SPECS = build_mesh_specs({
    { "59274", 3, 3, 3, "center", 247, 161, 161 }, { "54402", 3.02, 2.88, 3.1, "center", 255, 255, 255 },
    { "59269", 3, 1, 3, "center", 247, 161, 161 }, { "90003", 3, 3, 3, "center", 255, 149, 160 },
    { "90002", 3, 3, 3, "center", 246, 161, 161 }, { "55702", 1, 1, 1, "bottom", 251, 52, 26 },
    { "58178", 10, 3.5, 10, "bottom", 229, 119, 169 }, { "58149", 6.5, 3.5, 6.5, "bottom", 100, 62, 48 },
    { "58068", 1.5, 1.54, 1.5, "bottom", 166, 236, 255 }, { "400808", 2, 2, 2, "bottom", 229, 10, 32 },
    { "57287", 2.5, 4, 4, "bottom", 210, 170, 123 }, { "58038", 1.5, 3, 2, "bottom", 235, 152, 152 },
    { "50299", 2, 3.5, 2, "bottom", 255, 225, 148 }, { "7000250", 1, 3.5, 1, "bottom", 220, 183, 135 },
    { "400807", 1.88, 1.42, 1.08, "bottom", 116, 142, 213 }, { "400895", 1.2, 1.8, 1.2, "bottom", 234, 149, 238 },
  }),
  FALLBACK_COLOR = rgb(255, 255, 255),
  FALLBACK_ICON = "official://image/11084",
  -- 逻辑外观到资源 ID 的可配置映射；缺项由 Appearance 回退到基础几何。
  MODELS = uri_map("official://mesh/", {
    SnakeHead = "59274", SnakeSegment = "59274", HeadingIndicator = "59274",
    Food1 = "55702", Food3 = "58178", Food5 = "58149", Food10 = "58068",
    SpeedPickup = "59274", SizePickup = "59274", MagnetPickup = "59274",
    InkBomb = "400808", AutoTurret = "57287", Scalpel = "58038", GoldenBell = "50299",
    Vacuum = "7000250", SpeedBoots = "400807", Giantize = "400895",
    GoldenBellShield = "59274", SpawnProtection = "59274",
  }),
  EFFECTS = uri_map("official://effect/", {
    InkBombWarning = "7188", InkBombExplosion = "1530", FireRing = "1290",
    MudSwampLanding = "325", MudSwampPool = "4150", AutoTurret = "5219",
    ScalpelSlash = "2276", GoldenBellShield = "713", SpawnProtection = "3290", DisguiseMine = "326",
    SpeedBoots = "1648", Giantize = "4134", Vacuum = "6079",
    Food10Drop = "3414", PickupSpark = "3414", ShieldSpawn = "2126",
    HitImpact = "2484", DeathBurst = "1530",
  }),
  AUDIO = uri_map("official://audio/", {
    InkBombExplosion = "10745", FireRing = "4881", MudSwamp = "10739", MudSwampLanding = "10739",
    AutoTurretAttack = "5128", ScalpelSlash = "10740", GoldenBellShield = "10741", DisguiseMine = "5078",
    FoodPickup = "5132", StatPickup = "5095", SkillPickup = "14838",
    Kill = "5111", Death = "5112", Food10Drop = "5061",
    SpeedBoots = "5067", Giantize = "10763", Vacuum = "5095",
    ShieldBreak = "5078", DangerWarning = "5132", SkillTrigger = "14838",
  }),
  ICONS = uri_map("official://image/", {
    InkBomb = "16577", InkBombWarning = "16577", InkBombProjectile = "16577", InkBombExplosion = "16577",
    FireRing = "14008", MudSwamp = "21675", MudSwampLanding = "21675", MudSwampPool = "21675",
    Scalpel = "15803", ScalpelSlash = "15803",
    GoldenBell = "14095", GoldenBellShield = "14095", DisguiseMine = "14107",
  }),
  APPEARANCE = {
    SnakeHead = app("sphere", 1.0, nil, 1, true, "solid", nil, 0),
    SnakeSegment = app("sphere", 1.0, nil, 0.42, true, "jelly", nil, 0),
    HeadingIndicator = app("sphere", 0.36, rgb(255, 250, 210), 0.95, true, "solid", nil, 0),
    Food1 = food_appearance(rgb(240, 96, 96)),
    Food3 = food_appearance(rgb(250, 170, 80)),
    Food5 = food_appearance(rgb(180, 130, 70), "solid"),
    Food10 = food_appearance(rgb(255, 215, 90)),
    SpeedPickup = app("sphere", 1.0, rgb(58, 154, 255), 1, true),
    SizePickup = app("sphere", 1.0, rgb(80, 200, 120), 1, true),
    MagnetPickup = app("sphere", 1.0, rgb(170, 120, 255), 1, true),
    InkBomb = app("sphere", 0.8, rgb(35, 35, 48), 1),
    MudSwamp = app("sphere", 0.8, rgb(92, 64, 42), 1, true),
    Scalpel = app("sphere", 0.8, rgb(220, 244, 255), 1),
    GoldenBell = app("sphere", 0.8, rgb(255, 205, 76), 1),
    Vacuum = app("sphere", 0.8, rgb(105, 210, 255), 1),
    SpeedBoots = app("sphere", 0.8, rgb(58, 154, 255), 1),
    Giantize = app("sphere", 0.8, rgb(80, 200, 120), 1),
    InkBombWarning = app("ring", nil, rgb(255, 72, 72), 0.55, true),
    InkBombProjectile = app("sphere", 0.9, rgb(35, 35, 48), 1, true),
    InkBombExplosion = app("disc", nil, rgb(255, 96, 32), 0.84, true),
    MudSwampLanding = app("ring", nil, rgb(139, 94, 52), 0.5, true),
    MudSwampPool = app("cylinder", nil, rgb(92, 64, 42), 0.72, true),
    FireRing = app("ring", nil, rgb(255, 92, 24), 0.85, true),
    AutoTurret = app("cylinder", 1.2, nil, 1, true),
    AutoTurretAttack = app("line", 0.45, rgb(255, 226, 122), 0.95, true, nil, 0.45),
    ScalpelSlash = app("trail", 1, rgb(220, 244, 255), 0.88, true),
    GoldenBellShield = app("sphere", nil, rgb(255, 205, 76), 0.2, true),
    SpawnProtection = app("sphere", nil, rgb(105, 210, 255), 0.2, true),
  },
  TIMING = {
    -- 墨汁炸弹的爆炸判定由服务端权威推进，0.2 s 只控制爆炸视觉淡出，不参与命中时序。
    InkBombExplosionTicks = VISUAL_PULSE_TICKS,
    -- 自动炮台权威间隔为 Config.SKILLS.AutoTurret.ATTACK_INTERVAL_S；30 Hz 以 7/8 tick 交替，
    -- 此处 0.2 s 仅控制命中连线的表现留存，不形成独立权威时序。
    AutoTurretAttackTicks = VISUAL_PULSE_TICKS,
  },
  PICKUP_MOTION = PICKUP_MOTION,
  PICKUP_HALO = PICKUP_HALO,
  -- 2026-12-27 SE 实机 6 向射线全量标定：覆盖全部 17 种 Protocol.PICKUP_KINDS（DisguiseMine 共享 Food5 条目）。
  -- 仅作用于地面 Pickup 与放置态 DisguiseMine，不改变 SnakeHead、已部署 AutoTurret 与头顶 HeldSkill。
  PICKUP_CALIBRATION = build_pickup_calibration({
    { "Food1", "55702", "food", 1.000, 1.000, 1.000, 0, 0, 0.0000, 0.5000, 0.0000 },
    { "Food3", "58178", "food", 10.479, 3.481, 10.479, 20, 0, 0.0000, 1.7475, 0.0000 },
    { "Food5", "58149", "food", 6.720, 3.489, 6.720, 0, 0, 0.0000, 1.7444, 0.0000 },
    { "Food10", "58068", "food", 1.500, 1.540, 1.500, 0, 0, 0.0000, 0.7800, -0.1300 },
    { "SpeedPickup", "59274", "stat", 3.013, 3.020, 3.013, 0, 0, 0.0000, 1.5000, 0.0000 },
    { "SizePickup", "59274", "stat", 3.013, 3.020, 3.013, 0, 0, 0.0000, 1.5000, 0.0000 },
    { "MagnetPickup", "59274", "stat", 3.013, 3.020, 3.013, 0, 0, 0.0000, 1.5000, 0.0000 },
    { "InkBomb", "400808", "skill", 2.200, 1.907, 2.200, 10, 0, 0.0000, 0.9701, -0.1224 },
    { "FireRing", "59269", "skill", 3.180, 1.000, 3.180, 28, 0, 0.0000, 0.5000, 0.0000 },
    { "MudSwamp", "54402", "skill", 3.020, 2.880, 3.100, 0, 0, 0.0000, 0.0000, 0.0000 },
    { "AutoTurret", "57287", "skill", 2.500, 3.117, 1.880, 0, 0, 0.0000, 1.6235, 0.0959 },
    { "Scalpel", "58038", "skill", 1.500, 3.000, 2.000, 15, 0, 0.0000, 1.5000, 0.0000 },
    { "GoldenBell", "50299", "skill", 1.942, 3.009, 1.942, 12, 0, 0.0000, 1.6596, -0.2210 },
    { "Vacuum", "7000250", "skill", 3.136, 0.971, 0.933, 0, 28, -0.1678, 0.4855, 0.0000 },
    { "SpeedBoots", "400807", "skill", 1.885, 1.404, 1.080, 12, 0, -0.0324, 0.6980, 0.0000 },
    { "Giantize", "400895", "skill", 1.200, 1.800, 1.200, 12, 0, 0.0000, 0.9000, 0.0000 },
  }),
}

---@type any
local FrozenVisualConfig = freeze(VisualConfig, "VisualConfig 为只读配置，禁止修改字段: ")

return FrozenVisualConfig
