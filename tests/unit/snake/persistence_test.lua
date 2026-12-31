local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Core = require("server.arena.api")
local Host = require("server.gate.api").Host
local H = require("tests.support.arena_test_helpers")
local FakeServices = require("tests.support.fake_services")
local HH = require("tests.support.host_test_helpers")
local ServerApp = require("tests.support.server_gate_harness")

local KILLS, REVIVES = Protocol.LEADERBOARD_BOARDS.KILLS, Protocol.LEADERBOARD_BOARDS.REVIVES
local SCHEMA_V, raw_id = ServerApp.Persistence.SCHEMA_VERSION, ServerApp.GoodsCatalog.get_raw_id
local KILL_ID, REVIVE_ID = 1001, 1002
local eq, same, fields, ok_t = assert.are.equal, assert.are.same, H.assert_fields, assert.is_true

local function bind(fn, target)
  return function(...)
    local ok, res = pcall(fn, target, ...)
    if not ok then return false, nil, tostring(res) end
    return true, res, nil
  end
end

local function archive_port(archive, clock)
  return {
    resolve_id = function(name) return archive:GetCustomArchiveIdByName(name) end,
    now = function() return clock.now end,
    read = function(player, id, guard)
      if guard and not guard() then return false, nil, "stale_task" end
      local called, value = pcall(archive.GetCustomArchive, archive, player, id)
      if guard and not guard() then return false, nil, "stale_task" end
      if not called then return false, nil, tostring(value) end
      return true, value, nil
    end,
    write = function(player, id, value, guard)
      if guard and not guard() then return false, "stale_task" end
      local called, err = pcall(archive.SetCustomArchive, archive, player, id, value)
      if not called then return false, tostring(err) end
      return true, nil
    end,
  }
end

local function new_env(max_retries, preload)
  local ds = FakeServices.DataStoreService.new()
  local acc = ds:GetDataStore("snake_accounts", "global")
  local archive, clock = FakeServices.ArchiveService.new(), { now = 0 }
  local ports = {
    account_store = { get_async = bind(acc.GetAsync, acc), update_async = bind(acc.UpdateAsync, acc) },
    archive = archive_port(archive, clock),
    max_retries = max_retries, archive_backoff_s = 2, archive_max_failures = 2,
  }
  local p = ServerApp.Persistence.new(ports)
  if preload ~= nil then ok_t(p:load_account(preload)) end
  return p, acc, archive, ports, clock
end

local function open(p, aid, uid)
  local player = { UserId = uid or aid }
  local state = assert(p:open_archive_session(aid, player))
  return state, player
end

local function set_calls(archive, id)
  local count = 0
  for _, call in ipairs(archive.calls) do
    if call.op == "set" and (id == nil or call.id == id) then count = count + 1 end
  end
  return count
end

local function assert_load_fail(p, acc, key, exp_err, exp_gold)
  local ok, rec, err = p:load_account(key)
  assert.is_nil(rec)
  same({ false, exp_err, "load_failed" }, { ok, err, p:get_status(key) })
  if exp_gold ~= nil then eq(exp_gold, acc.data[key].gold_beans) end
end

local function assert_upd_blocked(p, key)
  local ok, _, err = p:update_account(key, function(cur)
    cur.gold_beans = 0
    return cur
  end)
  same({ false, "account_not_loaded" }, { ok, err })
end

describe("server.gate Persistence 持久化端口与重试", function()
  it("账号加载默认记录、读失败阻断写回、高版本与损坏拒载及旧档兼容迁移", function()
    local p, acc = new_env(2)
    local ok, rec, err = p:load_account("acc-new")
    ok_t(ok, tostring(err))
    fields(rec, {
      schema_version = 2, gold_beans = 0, paradise_coins = 0, lifetime_kill_count = 0, lifetime_revive_count = 0,
    })
    eq("loaded", p:get_status("acc-new"))
    assert.is_nil(acc.data["acc-new"])

    local lv = { SNAKE_BODY = 3, SPEED = 2, SIZE = 1, MAGNET = 4, REVIVE_TIME_CARD = 2 }
    acc.data["acc-fail"], acc.get_failures = {
      schema_version = SCHEMA_V, gold_beans = 88, paradise_coins = 200,
      lifetime_kill_count = 12, lifetime_revive_count = 7, permanent_levels = lv,
    }, 3
    local l_ok, l_rec, l_err = p:load_account("acc-fail")
    assert.is_nil(l_rec)
    same({ false, "string", "load_failed", 3 }, { l_ok, type(l_err), p:get_status("acc-fail"), #p:get_errors() })
    assert_upd_blocked(p, "acc-fail")
    same({ 88, 0 }, { acc.data["acc-fail"].gold_beans, HH.count_store_calls(acc, "UpdateAsync") })
    local r_ok, r_rec = p:load_account("acc-fail")
    local ctx, sim = p:get_account_context("acc-fail"), Core.Simulation.new()
    same({ true, "loaded", 88, 3 }, {
      r_ok, p:get_status("acc-fail"), r_rec.gold_beans, r_rec.permanent_levels.SNAKE_BODY,
    })
    fields(ctx, { gold_beans = 88, paradise_coins = 200, lifetime_revive_count = 7, permanent_levels = lv })
    local inj_ok, inj_err = sim:set_account_context("acc-fail", ctx)
    ok_t(inj_ok, tostring(inj_err))
    fields(sim:validate_purchase("acc-fail", Protocol.UPGRADES.SNAKE_BODY), { balance = 0, level = 3 })

    local p2, acc2 = new_env(1)
    acc2.data["acc-future"], acc2.data["acc-corrupt"] = { schema_version = 3, gold_beans = 999 }, "not-a-table"
    assert_load_fail(p2, acc2, "acc-future", "unsupported_schema_version", 999)
    assert_upd_blocked(p2, "acc-future")
    assert_load_fail(p2, acc2, "acc-corrupt", "corrupted_record")
    same({ 999, "not-a-table" }, { acc2.data["acc-future"].gold_beans, acc2.data["acc-corrupt"] })

    acc2.data["acc-legacy"] = {
      gold_beans = 42, lifetime_kill_count = 5,
      permanent_levels = { SPEED = 3, LEGACY_UNKNOWN = 7, DEPRECATED_TAG = "old" },
    }
    local leg_ok, leg_rec = p2:load_account("acc-legacy")
    local exp_lvl = { SNAKE_BODY = 0, SPEED = 3, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 }
    ok_t(leg_ok)
    fields(leg_rec, { schema_version = 2, gold_beans = 42, lifetime_kill_count = 5, permanent_levels = exp_lvl })
    fields(leg_rec.permanent_levels, { LEGACY_UNKNOWN = H.NIL, DEPRECATED_TAG = H.NIL })
    local lctx = p2:get_account_context("acc-legacy")
    fields(lctx, { gold_beans = 42, paradise_coins = 0, lifetime_revive_count = 0, permanent_levels = exp_lvl })
    local i2_ok, i2_err = Core.Simulation.new():set_account_context("acc-legacy", lctx)
    ok_t(i2_ok, tostring(i2_err))
    for _, c in ipairs({
      { "acc-bad-body-max", { SNAKE_BODY = 100 } }, { "acc-bad-card-max", { REVIVE_TIME_CARD = 100 } },
      { "acc-bad-negative", { SPEED = -1 } }, { "acc-bad-float", { SIZE = 1.5 } },
      { "acc-bad-string", { MAGNET = "2" } },
    }) do
      acc2.data[c[1]] = { schema_version = SCHEMA_V, gold_beans = 10, permanent_levels = c[2] }
      assert_load_fail(p2, acc2, c[1], "invalid_field:permanent_levels", 10)
    end
    for card_lv = 0, 12 do
      local acc_id = "acc-legacy-card-" .. card_lv
      acc2.data[acc_id] = { schema_version = SCHEMA_V, gold_beans = 10, permanent_levels = { REVIVE_TIME_CARD = card_lv } }
      local lok, lrec = p2:load_account(acc_id)
      ok_t(lok)
      fields(lrec.permanent_levels, { REVIVE_TIME_CARD = card_lv })
    end
  end)

  it("update_account 有限重试、冲突重入、副本隔离与损坏记录中止更新", function()
    local p, acc = new_env(nil, "acc-1")
    local calls = 0

    local function add10(rec)
      calls, rec.gold_beans = calls + 1, rec.gold_beans + 10
      return rec
    end

    acc.update_failures = 2
    local ok, upd = p:update_account("acc-1", add10)
    same({ true, 1, 10, 10, 2 }, {
      ok, calls, upd.gold_beans, acc.data["acc-1"].gold_beans, acc.data["acc-1"].schema_version,
    })
    calls, acc.conflict_retries = 0, 2
    local c_ok, c_upd = p:update_account("acc-1", add10)
    same({ true, 3, 20, 20 }, { c_ok, calls, c_upd.gold_beans, acc.data["acc-1"].gold_beans })
    c_upd.gold_beans = 999
    eq(20, p:get_account_context("acc-1").gold_beans)

    local p2, acc2 = new_env(1, "acc-race")
    acc2.data["acc-race"] = { schema_version = SCHEMA_V + 5, gold_beans = 555 }
    local called = false
    local r_ok, _, r_err, aborted = p2:update_account("acc-race", function(rec)
      called, rec.gold_beans = true, 1
      return rec
    end)
    same({ false, "unsupported_schema_version", false, true }, { r_ok, r_err, called, aborted })
    fields(acc2.data["acc-race"], { gold_beans = 555, schema_version = SCHEMA_V + 5 })
  end)

  it("自定义存档按名解析并累计绝对值，同增量幂等与冲突拒绝，本地档案同步记账", function()
    local p, acc, archive = new_env(1, "acc-1")
    open(p, "acc-1")
    local ok, total = p:record_leaderboard_delta(KILLS, "acc-1", 2, "ld:kill:1")
    same({ true, 2, 2, 2 }, { ok, total, archive:value(KILL_ID, "acc-1"), acc.data["acc-1"].lifetime_kill_count })
    local dup_ok, dup_total = p:record_leaderboard_delta(KILLS, "acc-1", 2, "ld:kill:1")
    same({ true, 2, 2 }, { dup_ok, dup_total, archive:value(KILL_ID, "acc-1") })
    local bad_ok, bad_total, bad_err = p:record_leaderboard_delta(KILLS, "acc-1", 3, "ld:kill:1")
    same({ false, nil, "delta_id_conflict" }, { bad_ok, bad_total, bad_err })
    local inv_ok, _, inv_err = p:record_leaderboard_delta(KILLS, "", 1, "ld:invalid")
    same({ false, "invalid_account_id" }, { inv_ok, inv_err })
    local rev_ok, rev_total = p:record_leaderboard_delta(REVIVES, "acc-1", 1, "ld:revive:1", nil)
    same({ true, 1, 1, 1 }, {
      rev_ok, rev_total, archive:value(REVIVE_ID, "acc-1"), acc.data["acc-1"].lifetime_revive_count,
    })
    ok_t(set_calls(archive, KILL_ID) == 1 and set_calls(archive, REVIVE_ID) == 1)
  end)

  it("非 table 引擎玩家对象经只读 UserId 属性匹配内嵌榜本人名次，与账号 token 独立", function()
    local uid = "engine+user/id="
    local aid = assert(Kernel.AccountToken.encode(uid))
    local p, acc, archive = new_env(1, aid)
    local player = coroutine.create(function() end)
    debug.setmetatable(player, { __index = { UserId = uid } })
    assert(p:open_archive_session(aid, player))
    local ok, total = p:record_leaderboard_delta(KILLS, aid, 2, "ld:engine:1")
    same({ true, 2, 2, 2 }, { ok, total, archive:value(KILL_ID, uid), acc.data[aid].lifetime_kill_count })
    local raw_index = { by_account = { [uid] = { rank = 4, value = 2 } } }
    same({ ranked = true, rank = 4, value = 2 }, p:leaderboard_self(KILLS, aid, raw_index))
    local token_index = { by_account = { [aid] = { rank = 4, value = 2 } } }
    same({ ranked = true, rank = 4, value = 2 }, p:leaderboard_self(KILLS, aid, token_index))
  end)

  it("写入失败保留待写增量并按退避补写；本地记账失败不回滚已写自定义存档", function()
    local p, acc, archive, _, clock = new_env(1, "acc-1")
    open(p, "acc-1")
    archive.set_failures[REVIVE_ID] = 1
    local ok, total, err = p:record_leaderboard_delta(REVIVES, "acc-1", 1, "ld:retry:1")
    same({ false, 1, "simulated_archive_set_error" }, { ok, total, err })
    assert.is_nil(archive:value(REVIVE_ID, "acc-1"))
    assert.is_nil(acc.data["acc-1"])
    eq(1, p:get_account_context("acc-1").lifetime_revive_count)
    clock.now = 1
    ok_t(p:retry_pending_leaderboards())
    same({ 1, 1 }, { archive:value(REVIVE_ID, "acc-1"), acc.data["acc-1"].lifetime_revive_count })
    ok_t(p:retry_pending_leaderboards())
    eq(2, set_calls(archive, REVIVE_ID))

    local p2, acc2, archive2 = new_env(1, "acc-2")
    open(p2, "acc-2")
    acc2.update_failures = 10
    local l_ok, l_total = p2:record_leaderboard_delta(KILLS, "acc-2", 1, "ld:local:1")
    same({ false, 1, 1 }, { l_ok, l_total, archive2:value(KILL_ID, "acc-2") })
    assert.is_nil(acc2.data["acc-2"])
    acc2.update_failures = 0
    local projected = set_calls(archive2, KILL_ID)
    ok_t(p2:retry_pending_leaderboards())
    same({ 1, 1 }, { archive2:value(KILL_ID, "acc-2"), acc2.data["acc-2"].lifetime_kill_count })
    eq(projected, set_calls(archive2, KILL_ID))
  end)

  it("未配置项按项跳过不阻塞已配置项；非法历史读数保护旧值并在补读后合并增量", function()
    local p, acc, archive = new_env(1, "acc-skip")
    archive.names["全服复活数"] = nil
    open(p, "acc-skip")
    local rev_ok, rev_total = p:record_leaderboard_delta(REVIVES, "acc-skip", 2, "ld:skip:rev")
    same({ true, 0, 2, 0 }, { rev_ok, rev_total, acc.data["acc-skip"].lifetime_revive_count, set_calls(archive) })
    local kill_ok, kill_total = p:record_leaderboard_delta(KILLS, "acc-skip", 1, "ld:skip:kill")
    same({ true, 1, 1 }, { kill_ok, kill_total, archive:value(KILL_ID, "acc-skip") })

    local p2, acc2, archive2 = new_env(1, "acc-protect")
    archive2.data[KILL_ID] = { ["acc-protect"] = "corrupt" }
    open(p2, "acc-protect")
    local bad_ok, bad_total, bad_err = p2:record_leaderboard_delta(KILLS, "acc-protect", 1, "ld:protect:1")
    same({ false, 1, "invalid_archive_value", "corrupt", 0 }, {
      bad_ok, bad_total, bad_err, archive2:value(KILL_ID, "acc-protect"), set_calls(archive2, KILL_ID),
    })
    archive2.data[KILL_ID]["acc-protect"] = 7
    ok_t(p2:retry_pending_leaderboards())
    same({ 8, 1 }, { archive2:value(KILL_ID, "acc-protect"), acc2.data["acc-protect"].lifetime_kill_count })
  end)

  it("旧会话让位于同账号新会话后，挂起的旧写回不得覆盖新会话累计值", function()
    local p, acc, archive, ports = new_env(1, "acc-old")
    local state, old_player = open(p, "acc-old")
    local original_write = ports.archive.write
    ports.archive.write = function(player, id, value, guard)
      if player == old_player and value == 3 then coroutine.yield("old-write") end
      if guard and not guard() then return false, "stale_task" end
      return original_write(player, id, value, guard)
    end
    ok_t(p:record_leaderboard_delta(KILLS, "acc-old", 1, "ld:old:base"))
    local late = coroutine.create(function()
      return p:record_leaderboard_delta(KILLS, "acc-old", 2, "ld:old:late")
    end)
    local resumed, result = coroutine.resume(late)
    ok_t(resumed and result == "old-write")
    assert.are.equal("suspended", coroutine.status(late))
    ok_t(state.active)
    open(p, "acc-old", "acc-old")
    local new_ok, new_total = p:record_leaderboard_delta(KILLS, "acc-old", 1, "ld:new:1")
    same({ true, 2, 2 }, { new_ok, new_total, archive:value(KILL_ID, "acc-old") })
    local resumed2 = coroutine.resume(late)
    assert.is_true(resumed2)
    assert.are.equal("dead", coroutine.status(late))
    same({ 2, 2 }, { archive:value(KILL_ID, "acc-old"), acc.data["acc-old"].lifetime_kill_count })
  end)

  it("经 Host 门面读取旧档并保持 v3 复活商城条目顺序与购买落盘", function()
    local fake = HH.new_fake_host()
    fake:install()
    local ok, err = pcall(function()
      local acc = fake:account_store()
      acc.data["acc-host-legacy"] = {
        gold_beans = 50, lifetime_kill_count = 2,
        permanent_levels = { SPEED = 3, REVIVE_TIME_CARD = 12, LEGACY_UNKNOWN = 9, OLD_META = "v0" },
      }
      HH.mount_with_gm()
      local p = fake:make_player("acc-host-legacy")
      HH.spawn_board_player(fake, p)
      eq("loaded", Host.get_account_status("acc-host-legacy"))
      HH.wait_until_revive_waiting(fake, p)
      local snap, raw = HH.latest_snapshot_any(fake, p)
      assert.is_not_nil(raw)
      local exp_shop, seg, prev = {}, assert(raw.payload.wire:match('"shop":%b{}')), 0
      for _, sp in ipairs({
        { "SNAKE_BODY", 0, 99, 5, false }, { "SPEED", 3, 30, 15, false }, { "SIZE", 0, 30, 10, false },
        { "MAGNET", 0, 30, 20, false }, { "REVIVE_TIME_CARD", 12, 99, 5, false },
      }) do
        exp_shop[sp[1]] = { level = sp[2], max_level = sp[3], price_gold_beans = sp[4], at_max_level = sp[5] }
        local pos = assert(seg:find('"' .. sp[1] .. '":', 1, true), "缺少商城条目: " .. sp[1])
        ok_t(pos > prev, "v3 复活商城条目顺序漂移: " .. sp[1])
        prev = pos
      end
      fields(assert(assert(snap).local_player), {
        upgrades = { SNAKE_BODY = 0, SPEED = 3, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 12 }, shop = exp_shop,
      })
      eq(Protocol.VERSION, raw.payload.version)
      HH.send_command_as(fake, p, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
        request_id = "legacy-buy-size-1", product = Protocol.UPGRADES.SIZE,
      }))
      fake.commodity_service:complete_purchase(raw_id(Protocol.UPGRADES.SIZE), 1, p)
      same(
        { SNAKE_BODY = 0, SPEED = 3, SIZE = 1, MAGNET = 0, REVIVE_TIME_CARD = 12 },
        acc.data["acc-host-legacy"].permanent_levels
      )
    end)
    Host.dispose()
    fake:uninstall()
    ok_t(ok, tostring(err))
  end)
end)
