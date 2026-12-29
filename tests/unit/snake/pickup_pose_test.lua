-- 地面拾取物校准与 Doom 风格 60Hz 悬空自转单元测试：全部通过公开门面与宿主端口验证。
local ArenaViewApi = require("client.arena_view.api")
local ClientApp = require("client.gate.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeHost = require("tests.support.fake_host")
local FakeWorld = require("tests.support.fake_world")
local ArenaHelpers = require("tests.support.arena_test_helpers")

local Config = ArenaViewApi.Config
local PickupPose = ArenaViewApi.PickupPose
local BS = ClientApp.Bootstrap
local CH, PK, PLK, PSK = Protocol.CHANNELS, Protocol.PICKUP_KINDS, Protocol.PLACED_KINDS, Protocol.SKILLS

-- 独立于被测实现的 3x3 矩阵乘法，用于可证伪核对姿态合成公式。
local function mat3_mul(a, b)
  local out = {}
  for r = 1, 3 do
    out[r] = {}
    for c = 1, 3 do
      out[r][c] = a[r][1] * b[1][c] + a[r][2] * b[2][c] + a[r][3] * b[3][c]
    end
  end
  return out
end

local function ref_rot_yxz(yaw, pitch, roll)
  local cy, sy = math.cos(yaw), math.sin(yaw)
  local cp, sp = math.cos(pitch), math.sin(pitch)
  local cr, sr = math.cos(roll), math.sin(roll)
  local ry = { { cy, 0, sy }, { 0, 1, 0 }, { -sy, 0, cy } }
  local rx = { { 1, 0, 0 }, { 0, cp, -sp }, { 0, sp, cp } }
  local rz = { { cr, -sr, 0 }, { sr, cr, 0 }, { 0, 0, 1 } }
  return mat3_mul(mat3_mul(ry, rx), rz)
end

describe("client 拾取物校准、姿态矩阵合成与 60Hz 悬空自转", function()
  it("全部 17 种 Protocol.PICKUP_KINDS 完整登记、分级尺寸准确且 DisguiseMine 与 Food5 同源冻结", function()
    local cal_map = Config.PICKUP_CALIBRATION
    local count = 0
    for _, kind in pairs(PK) do
      count = count + 1
      local entry = assert(cal_map[kind], "缺少拾取物校准项: " .. kind)
      assert.is_true(type(entry.mesh_id) == "string" and entry.mesh_id:match("^official://mesh/%d+$") ~= nil, kind)
      assert.is_true(entry.scale > 0 and entry.half_y > 0 and entry.animated == true, kind)
      assert.is_false(pcall(function() entry.scale = 999 end), kind .. " 校准表必须只读冻结")
    end
    assert.are.equal(17, count)
    assert.are.same(cal_map.Food5, cal_map.DisguiseMine, "DisguiseMine 必须与 Food5 保持完全同源校准参数")
    assert.are.equal(1.15, cal_map.Food1.target_diameter_m)
    assert.are.equal(1.15, cal_map.Food5.target_diameter_m)
    assert.are.equal(1.35, cal_map.SpeedPickup.target_diameter_m)
    assert.are.equal(1.55, cal_map.Vacuum.target_diameter_m)
    -- 球体在 55° 投影包络下严格保持 scale = target_d / diameter。
    assert.is_near(1.0 / 3.0, PickupPose.compute_proj55_scale(3, 3, 3, 1.0, 1.35), 1e-12)
    -- 轻量地面辨识光环边界：属性球三色 + 技能金色；食物、伪装地雷、已部署炮台与头顶技能均返回 nil。
    local sm, sd, sc, sh, st, sa = PickupPose.resolve_halo("Pickup", PK.SPEED_PICKUP)
    assert.are.equal("official://mesh/59269", sm)
    assert.is_near(1.35 * 1.18, sd, 1e-9)
    assert.are.same(Config.PICKUP_HALO.colors.SpeedPickup, sc)
    assert.is_true(sh > 0 and st > 0 and sa > 0 and sa < 1)
    local km, kd, kc = PickupPose.resolve_halo("Pickup", PK.VACUUM)
    assert.are.equal("official://mesh/59269", km)
    assert.is_near(1.55 * 1.18, kd, 1e-9)
    assert.are.same(Config.PICKUP_HALO.colors.skill, kc)
    assert.is_nil(PickupPose.resolve_halo("Pickup", PK.FOOD1))
    assert.is_nil(PickupPose.resolve_halo("Pickup", PK.FOOD5))
    assert.is_nil(PickupPose.resolve_halo("DisguiseMine", "Food5"))
    assert.is_nil(PickupPose.resolve_halo("AutoTurret", "AutoTurret"))
    assert.is_nil(PickupPose.resolve_halo("HeldSkill", "Vacuum"))
  end)

  it("姿态矩阵合成与独立 Ry*Rx*Rz*T(-pivot) 逐分量一致，且枢轴随 scale 联动绕几何中心零甩圈", function()
    local cases = {
      { yaw = 0.0, pitch = 0.0, roll = 0.0, px = 0, py = 0.5, pz = 0 },
      { yaw = math.rad(37), pitch = math.rad(15), roll = math.rad(-12), px = 0.12, py = 0.78, pz = -0.13 },
      { yaw = math.rad(-145), pitch = math.rad(28), roll = math.rad(28), px = -0.1678, py = 0.4855, pz = 0.04 },
    }
    for idx, c in ipairs(cases) do
      local ax, ay, az = 12.5, 1.35, -7.25
      local tx, ty, tz, r00, r01, r02, r10, r11, r12, r20, r21, r22 = PickupPose.compose_cframe_components(
        ax, ay, az, c.yaw,
        math.cos(c.pitch), math.sin(c.pitch), math.cos(c.roll), math.sin(c.roll),
        c.px, c.py, c.pz
      )
      local ref = ref_rot_yxz(c.yaw, c.pitch, c.roll)
      local got = { { r00, r01, r02 }, { r10, r11, r12 }, { r20, r21, r22 } }
      for r = 1, 3 do
        for col = 1, 3 do
          assert.is_near(ref[r][col], got[r][col], 1e-12, "case " .. idx)
        end
      end
      -- 局部枢轴点 p = (px, py, pz) 经变换后必须精确落在世界锚点 (ax, ay, az)，水平偏心为 0。
      local wx = tx + r00 * c.px + r01 * c.py + r02 * c.pz
      local wy = ty + r10 * c.px + r11 * c.py + r12 * c.pz
      local wz = tz + r20 * c.px + r21 * c.py + r22 * c.pz
      assert.is_near(ax, wx, 1e-12, "world anchor x")
      assert.is_near(ay, wy, 1e-12, "world anchor y")
      assert.is_near(az, wz, 1e-12, "world anchor z")
    end

    -- 验证 scale 与 meters_to_units 线性联动：四相位旋转下几何体心水平偏心恒为 0。
    local cal = Config.PICKUP_CALIBRATION.Vacuum
    for _, us in ipairs({ 1, 2 }) do
      local sc = cal.scale * us
      local px, py, pz = cal.pivot_x * sc, cal.pivot_y * sc, cal.pivot_z * sc
      for step = 0, 3 do
        local t = step * 1.0 -- 90°/s -> 每 1s 旋转 90°
        local tx, ty, tz, r00, r01, r02, r10, r11, r12, r20, r21, r22 =
          PickupPose.evaluate_motion(t, 42, 10, -5, cal, us)
        local cx = tx + r00 * px + r01 * py + r02 * pz
        local cz = tz + r20 * px + r21 * py + r22 * pz
        local ecc = math.sqrt((cx - 10 * us) ^ 2 + (cz - (-5 * us)) ^ 2)
        assert.is_true(ecc < 1e-11, string.format("us=%d step=%d ecc=%.3e", us, step, ecc))
        local cy = ty + r10 * px + r11 * py + r12 * pz
        local bottom_y = cy - cal.half_y * sc
        assert.is_true(bottom_y >= (PickupPose.trough_clearance_m(cal) - 1e-9) * us)
      end
    end
  end)

  it("全 17 种道具任意相位波谷不穿地，且 entity_id 确定性打散与非法输入降级", function()
    local cal_map = Config.PICKUP_CALIBRATION
    local min_clear = Config.PICKUP_MOTION.HOVER_CENTER_CLEARANCE_M - Config.PICKUP_MOTION.BOB_AMPLITUDE_M
    assert.is_true(min_clear > 0.1)
    for _, kind in pairs(PK) do
      local cal = cal_map[kind]
      local sc = cal.scale
      local px, py, pz = cal.pivot_x * sc, cal.pivot_y * sc, cal.pivot_z * sc
      local lowest_bot = math.huge
      for i = 0, 199 do
        local t = i * 0.01 -- 覆盖完整 2.0s 浮动周期
        local _, ty, _, _, _, _, r10, r11, r12 = PickupPose.evaluate_motion(t, 7, 0, 0, cal, 1)
        local cy = ty + r10 * px + r11 * py + r12 * pz
        local bot_y = cy - cal.half_y * sc
        if bot_y < lowest_bot then lowest_bot = bot_y end
      end
      assert.is_true(lowest_bot >= min_clear - 1e-6, string.format("%s 波谷穿地: %.4f", kind, lowest_bot))
    end

    -- 确定性相位打散：同 ID 一致、不同 ID 错开、非法输入归 0。
    local p1 = PickupPose.phase_for_entity(101)
    local p2 = PickupPose.phase_for_entity(101)
    local p3 = PickupPose.phase_for_entity(102)
    assert.are.equal(p1, p2)
    assert.is_true(p1 >= 0 and p1 < math.pi * 2)
    assert.is_true(math.abs(p1 - p3) > 0.5)
    for _, bad in ipairs({ nil, "abc", 0 / 0, math.huge, -math.huge }) do
      assert.are.equal(0, PickupPose.phase_for_entity(bad))
    end
  end)

  it("60Hz 热路径零表分配：150 实体 × 300 帧 evaluate_motion Lua GC 增长为 0 KB", function()
    local cals = {}
    for _, kind in pairs(PK) do cals[#cals + 1] = Config.PICKUP_CALIBRATION[kind] end
    local cal_count = #cals
    -- 预热
    for i = 1, 150 do
      PickupPose.evaluate_motion(0.016, i, i, -i, cals[(i - 1) % cal_count + 1], 1)
    end
    collectgarbage("collect")
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = collectgarbage("count")
    local sink = 0
    for frame = 1, 300 do
      local t = frame * (1 / 60)
      for i = 1, 150 do
        local tx, ty, tz, r00 = PickupPose.evaluate_motion(t, i, i * 0.5, -i * 0.5, cals[(i - 1) % cal_count + 1], 1)
        sink = sink + tx + ty + tz + r00
      end
    end
    local growth_kb = collectgarbage("count") - before_kb
    collectgarbage("restart")
    assert.is_true(sink == sink)
    assert.is_true(growth_kb == 0, string.format("热路径产生非零堆分配: %.4f KB", growth_kb))
  end)

  it("耦合边界与 12 参自验证：Food5 与放置态 DisguiseMine 60Hz 同步悬空旋转，部署炮台与头顶技能零副作用", function()
    assert.is_false(PickupPose.verify_cframe12_fastpath(nil))
    assert.is_false(PickupPose.verify_cframe12_fastpath({ New = function() return {} end }))
    assert.is_nil(PickupPose.resolve_calibration("AutoTurret", "AutoTurret"))
    assert.is_nil(PickupPose.resolve_calibration("HeldSkill", "Vacuum"))
    assert.is_nil(PickupPose.resolve_calibration("SnakeHead", "SnakeHead"))
    assert.are.equal(Config.PICKUP_CALIBRATION.Food5, PickupPose.resolve_calibration("Pickup", "Food5"))
    assert.are.equal(Config.PICKUP_CALIBRATION.Food5, PickupPose.resolve_calibration("DisguiseMine", "Food5"))

    local fake = FakeHost.new()
    fake:install()
    local world, restore_world = FakeWorld.install(fake)
    local ok_run, run_err = pcall(function()
      assert.is_true(PickupPose.verify_cframe12_fastpath(_G.CFrame))
      assert.is_true(BS.init({ local_account_id = "acc-1" }))
      assert.is_true(BS.attach_visual_factory(assert(BS.create_visual_factory())))

      local snake = ArenaHelpers.make_snake({
        entity_id = 7, account_id = "acc-1", color_index = 3, x_m = 0, y_m = 0, score = 20,
        held_skill = PSK.AUTO_TURRET,
      })
      local food5 = { entity_id = 101, pickup_kind = PK.FOOD5, x_m = 6, y_m = 0, pool = Protocol.PICKUP_POOLS.NATURAL }
      local speed = { entity_id = 102, pickup_kind = PK.SPEED_PICKUP, x_m = -12, y_m = 0, pool = Protocol.PICKUP_POOLS.NATURAL }
      local vacuum = { entity_id = 103, pickup_kind = PK.VACUUM, x_m = 14, y_m = 0, pool = Protocol.PICKUP_POOLS.NATURAL }
      local mine = {
        entity_id = 101, kind = PLK.DISGUISE_MINE, owner_id = 7, color_index = 3,
        x_m = 10, y_m = 0, radius_m = 1, remaining_ticks = 900, activation_ticks = 0, disguise_as = "Food5",
      }
      local turret = {
        entity_id = 202, kind = PLK.AUTO_TURRET, owner_id = 7, color_index = 8,
        x_m = -6, y_m = 0, radius_m = 10, remaining_ticks = 900, activation_ticks = 0, cooldown_ticks = 0,
      }
      local snap = ArenaHelpers.make_snapshot({
        seq = 1, tick = 30, snakes = { snake }, pickups = { food5, speed, vacuum }, placed = { mine, turret },
      })
      fake:remote(CH.SNAPSHOT):FireAllClients(assert(Protocol.encode(snap)))

      local function find_at(x, mesh)
        for _, u in ipairs(world.created) do
          if u.mesh_id == mesh and math.abs(u.Position.x - x) < 0.5 then return u end
        end
        return nil
      end

      local u_food5 = assert(find_at(6, "official://mesh/58149"))
      local u_mine = assert(find_at(10, "official://mesh/58149"))
      local u_turret = assert(find_at(-6, "official://mesh/57287"))
      local u_held = assert(find_at(0, "official://mesh/57287"))
      -- 属性球与技能道具拥有贴地辨识光环；Food5、DisguiseMine、已部署 AutoTurret 与头顶 HeldSkill 均无光环。
      local u_speed_halo = assert(find_at(-12, "official://mesh/59269"))
      local u_skill_halo = assert(find_at(14, "official://mesh/59269"))
      assert.is_near(Config.PICKUP_HALO.height_m, u_speed_halo.Position.y, 1e-6)
      assert.is_near(Config.PICKUP_HALO.height_m, u_skill_halo.Position.y, 1e-6)
      assert.are.equal(0, u_speed_halo.secondary_slot_writes)
      assert.are.equal(0, u_skill_halo.secondary_slot_writes)
      assert.is_nil(find_at(6, "official://mesh/59269"))
      assert.is_nil(find_at(10, "official://mesh/59269"))
      assert.is_nil(find_at(-6, "official://mesh/59269"))
      assert.is_nil(find_at(0, "official://mesh/59269"))

      local turret_pos0 = { u_turret.Position.x, u_turret.Position.y, u_turret.Position.z }
      local turret_sc0 = { u_turret.Scale.x, u_turret.Scale.y, u_turret.Scale.z }
      local held_pos0 = { u_held.Position.x, u_held.Position.y, u_held.Position.z }
      local held_sc0 = { u_held.Scale.x, u_held.Scale.y, u_held.Scale.z }
      local f5_calls0, mine_calls0 = u_food5.pivot_to_calls, u_mine.pivot_to_calls

      -- 连续推进 30 帧（0.5s，不发任何新快照），验证 60Hz 独立流畅旋转且放置态 DisguiseMine 与 Food5 完全一致。
      for _ = 1, 30 do
        fake.run_service.FrameUpdate:Fire(1 / 60)
      end

      assert.are.equal(f5_calls0 + 30, u_food5.pivot_to_calls)
      assert.are.equal(mine_calls0 + 30, u_mine.pivot_to_calls)
      assert.is_false(u_food5.IsStaticOptimization)
      assert.is_false(u_mine.IsStaticOptimization)
      -- 同 entity_id 下，放置态 DisguiseMine 与地面 Food5 的高度和旋转矩阵逐分量一致。
      assert.is_near(u_food5.CFrame.y, u_mine.CFrame.y, 1e-12)
      assert.is_near(u_food5.CFrame.r00, u_mine.CFrame.r00, 1e-12)
      assert.is_near(u_food5.CFrame.r02, u_mine.CFrame.r02, 1e-12)
      assert.are.same(u_food5.Scale, u_mine.Scale)
      assert.are.equal(0, u_food5.model_color1_writes)
      assert.are.equal(0, u_mine.model_color1_writes)
      assert.are.equal(0, u_food5.secondary_slot_writes)
      assert.are.equal(0, u_mine.secondary_slot_writes)

      -- 已部署 AutoTurret 与蛇头顶 HeldSkill 不受旋转、上下浮动与缩放副作用影响（HeldSkill 仅随首包外推的蛇头水平前移）。
      assert.are.equal(0, u_turret.pivot_to_calls)
      assert.are.equal(0, u_held.pivot_to_calls)
      assert.are.same(turret_pos0, { u_turret.Position.x, u_turret.Position.y, u_turret.Position.z })
      assert.are.same(turret_sc0, { u_turret.Scale.x, u_turret.Scale.y, u_turret.Scale.z })
      assert.is_near(held_pos0[2], u_held.Position.y, 1e-9)
      assert.is_near(held_pos0[3], u_held.Position.z, 1e-9)
      assert.are.same(held_sc0, { u_held.Scale.x, u_held.Scale.y, u_held.Scale.z })
    end)
    BS.dispose()
    restore_world()
    fake:uninstall()
    assert.is_true(ok_run, tostring(run_err))
  end)
end)
