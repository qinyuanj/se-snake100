local dkjson = require('dkjson')
local smoke = require('tools.smoke')
local Protocol = require('common.arena_messages.api').Protocol
local fake = require('tests.native.playtest_fake')

local function all_logs(calls)
  return table.concat(calls.logs, '\n')
end

local function goods_exec_entries(calls)
  local list = {}
  for _, entry in ipairs(calls.exec) do
    if entry.platform == 'server' and type(entry.code) == 'string' and entry.code:find('GetGoodsInfo', 1, true) then
      list[#list + 1] = entry
    end
  end
  return list
end

local function report_of(calls)
  local body = calls.files['D:/fake/repo/evidence/playtest-20261224-160000/report.json']
  assert.is_string(body)
  return dkjson.decode(body)
end

local function raw_id_of(product)
  for _, entry in ipairs(fake.GOODS_FIXTURE) do
    if entry.product == product then return entry.raw_id end
  end
  error('未知商品键: ' .. tostring(product))
end

describe('smoke 发布复核：商品只读可达性与主通道 GM 边界', function()
  it('--release-check 在 Studio 逐项查询 7 项正式商品且全部可售时通过，绝不支付或调 GetGoods', function()
    local deps, calls = fake.make({ server_studio = true, client_studio = true, ui_nodes = { { Name = 'gm_toggle', Visible = true } } })
    assert.are.equal(0, smoke.run(deps, smoke.parse_args({ '--release-check' })))
    assert.are.equal(7, #calls.goods_queries)
    local seen = {}
    for _, raw_id in ipairs(calls.goods_queries) do seen[raw_id] = (seen[raw_id] or 0) + 1 end
    for _, entry in ipairs(fake.GOODS_FIXTURE) do
      assert.are.equal(1, seen[entry.raw_id], '商品 RawId 应恰好查询一次: ' .. entry.product)
    end
    assert.are.equal(0, calls.prompt_calls)
    assert.are.equal(0, calls.get_goods_calls)
    local entries = goods_exec_entries(calls)
    assert.are.equal(1, #entries)
    assert.is_nil(entries[1].code:find('ShowGoodsPurchasePanel', 1, true))
    assert.is_nil(entries[1].code:find('GetGoods()', 1, true))
    assert.is_truthy(entries[1].code:find('goods_catalog', 1, true))
    local report = report_of(calls)
    assert.is_true(report.goods.ok)
    assert.are.equal(7, report.goods.total)
    for _, item in ipairs(report.goods.items) do
      assert.is_true(item.ok)
      assert.are.equal(1, item.batch_limit)
    end
    assert.is_true(report.gm_boundary.ok)
  end)

  it('商品缺失、IsForSale=false、查询抛错或 RawId 错配均失败并打印具体商品键与原因，仍查满 7 项', function()
    local missing_goods = fake.default_goods()
    missing_goods[raw_id_of('SPEED')] = nil
    local deps_missing, calls_missing = fake.make({ server_studio = true, goods = missing_goods })
    assert.are.equal(1, smoke.run(deps_missing, { release_check = true }))
    assert.is_truthy(all_logs(calls_missing):find('SPEED', 1, true), all_logs(calls_missing))
    assert.are.equal(7, #calls_missing.goods_queries)

    local off_goods = fake.default_goods()
    off_goods[raw_id_of('SNAKE_BODY')].IsForSale = false
    local deps_off, calls_off = fake.make({ server_studio = true, goods = off_goods })
    assert.are.equal(1, smoke.run(deps_off, { release_check = true }))
    assert.is_truthy(all_logs(calls_off):find('SNAKE_BODY', 1, true))

    local deps_err, calls_err = fake.make({
      server_studio = true,
      goods_query_error = { [raw_id_of('paradise_coin')] = '平台商品服务超时' },
    })
    assert.are.equal(1, smoke.run(deps_err, { release_check = true }))
    assert.is_truthy(all_logs(calls_err):find('paradise_coin', 1, true))
    assert.is_truthy(all_logs(calls_err):find('平台商品服务超时', 1, true))
    assert.are.equal(7, #calls_err.goods_queries)

    local bad_raw_goods = fake.default_goods()
    bad_raw_goods[raw_id_of('MAGNET')].RawId = 'wrong-raw-id'
    local deps_raw, calls_raw = fake.make({ server_studio = true, goods = bad_raw_goods })
    assert.are.equal(1, smoke.run(deps_raw, { release_check = true }))
    assert.is_truthy(all_logs(calls_raw):find('MAGNET', 1, true))
  end)

  it('商品 BatchLimit 不为 1（0、nil、2）时失败并打印具体商品键与 BatchLimit 原因，仍查满 7 项', function()
    local size_raw_id = raw_id_of('SIZE')
    local cases = {
      { label = '0', value = 0 },
      { label = 'nil', value = nil },
      { label = '2', value = 2 },
    }
    for _, case in ipairs(cases) do
      local goods = fake.default_goods()
      goods[size_raw_id].BatchLimit = case.value
      local deps, calls = fake.make({ server_studio = true, goods = goods })
      assert.are.equal(1, smoke.run(deps, { release_check = true }), 'BatchLimit=' .. case.label)
      local logs = all_logs(calls)
      assert.is_truthy(logs:find('SIZE', 1, true), logs)
      assert.is_truthy(logs:find('BatchLimit', 1, true), logs)
      assert.are.equal(7, #calls.goods_queries)
      local report = report_of(calls)
      assert.is_false(report.goods.ok)
      assert.are.equal(7, report.goods.total)
      local seen_size = false
      for _, item in ipairs(report.goods.items) do
        if item.product == 'SIZE' then
          seen_size = true
          assert.is_false(item.ok)
          assert.are.equal(case.value, item.batch_limit)
          assert.is_truthy(type(item.reason) == 'string' and item.reason:find('BatchLimit', 1, true))
        else
          assert.is_true(item.ok)
          assert.are.equal(1, item.batch_limit)
        end
      end
      assert.is_true(seen_size)
    end
  end)

  it('商品探针 exec 失败或返回条目数不为 7 时失败关闭返回 1', function()
    local deps = fake.make({ server_studio = true })
    local base = deps.capture_split
    deps.capture_split = function(spec)
      local has_goods = false
      for _, v in ipairs(spec.argv) do
        if type(v) == 'string' and v:find('GetGoodsInfo', 1, true) then has_goods = true end
      end
      if has_goods then return 0, dkjson.encode({ success = true, execution_mode = 'sync_eval', result = { ok = true, items = {} } }), '' end
      return base(spec)
    end
    assert.are.equal(1, smoke.run(deps, { release_check = true }))
  end)

  it('Studio 实机 quick 自动复核：主通道伪造 gm_command 被拒、正常转向生效并恢复朝向', function()
    local deps, calls, prod = fake.make({ server_studio = true, client_studio = true, initial_score = 200, initial_heading = 0.4 })
    assert.are.equal(0, smoke.run(deps, { timeout = 5 }))
    assert.are.equal(1, #calls.remote_fires)
    local names = {}
    for _, fire in ipairs(calls.remote_fires) do names[fire.name] = (names[fire.name] or 0) + 1 end
    assert.are.equal(1, names[Protocol.CHANNELS.COMMAND])
    assert.are.equal(0, calls.forged_applied)
    assert.are.equal(200, prod.score)
    assert.is_true(math.abs(prod.heading - 0.4) < 0.05, '恢复朝向应回到原朝向，实际 ' .. tostring(prod.heading))
    assert.is_true(#calls.directions >= 2)
    for _, remote in ipairs(calls.created_remotes) do
      assert.is_true(remote.destroyed, '临时 RemoteEvent 句柄必须 Destroy 清理')
    end
    for _, entry in ipairs(calls.exec) do
      if entry.platform == 'server' and entry.code then
        assert.is_nil(entry.code:find('RemoteEvent.New', 1, true), '服务端探针禁止新建 RemoteEvent')
      end
    end
    local report = report_of(calls)
    assert.is_true(report.gm_boundary.ok)

    local deps_broken = fake.make({ server_studio = true, client_studio = true, remote_new_fail_main = true })
    assert.are.equal(1, smoke.run(deps_broken, { timeout = 5 }), '主通道伪造包根本未发出时不得把 score 未变故判为拦截通过')
  end)

  it('普通主通道伪造 gm_command 改写 score 时失败并指出伪造违规', function()
    local deps, calls = fake.make({ server_studio = true, client_studio = true, accept_forged_on = 'main' })
    assert.are.equal(1, smoke.run(deps, { timeout = 5 }))
    local logs = all_logs(calls)
    assert.is_truthy(logs:find('score', 1, true) or logs:find('伪造', 1, true), logs)
  end)

  it('伪造后正常转向发送失败或朝向未变化（正常 seq/指令流被破坏）均失败返回 1', function()
    local deps_send = fake.make({ server_studio = true, client_studio = true, normal_turn_works = false })
    assert.are.equal(1, smoke.run(deps_send, { timeout = 5 }))
    local deps_noop, calls_noop = fake.make({ server_studio = true, client_studio = true, direction_noop = true })
    assert.are.equal(1, smoke.run(deps_noop, { timeout = 5 }))
    assert.is_truthy(all_logs(calls_noop):find('朝向', 1, true))
  end)

  it('商品 GetGoodsInfo 的 RawId 为 nil 也判失败（不再允许 nil 跳过核对）', function()
    local missing_raw = fake.default_goods()
    missing_raw[raw_id_of('SNAKE_BODY')] = { IsForSale = true, BatchLimit = 1 }
    local deps, calls = fake.make({ server_studio = true, goods = missing_raw })
    assert.are.equal(1, smoke.run(deps, { release_check = true }))
    assert.is_truthy(all_logs(calls):find('SNAKE_BODY', 1, true))
    assert.is_truthy(all_logs(calls):find('RawId', 1, true))
  end)

  it('H1/C6：主通道伪造使用合法 GM_COMMAND score.add 信封，监听器清理且仅收到 GM_INJECT 也判失败', function()
    local deps, calls = fake.make({ server_studio = true, client_studio = true })
    assert.are.equal(0, smoke.run(deps, { timeout = 5 }))
    assert.are.equal(1, #calls.remote_fires)
    for _, fire in ipairs(calls.remote_fires) do
      local msg = Protocol.decode_payload(fire.payload)
      assert.is_table(msg)
      assert.are.equal('gm_command', msg.type)
      assert.are.equal('score.add', msg.action)
      assert.are.equal(5000, msg.value)
      assert.are.equal(Protocol.CHANNELS.COMMAND, msg.channel)
      assert.is_string(msg.request_id)
    end
    assert.is_true(#calls.message_listeners >= 1)
    for _, entry in ipairs(calls.message_listeners) do
      assert.is_true(entry.disposed, '临时 on_message 监听器验证结束后必须 dispose')
    end

    local inject_only = fake.make({ server_studio = true, client_studio = true, force_gm_inject_on_forge = true })
    assert.are.equal(1, smoke.run(inject_only, { timeout = 5 }))
  end)

  it('C5：朝向须朝目标显著收敛而非噪声抖动，限频桶 rate_limited 可重试恢复', function()
    local noise, ncalls = fake.make({ server_studio = true, client_studio = true, turn_converge_fraction = 0.02 })
    assert.are.equal(1, smoke.run(noise, { timeout = 5 }))
    assert.is_truthy(all_logs(ncalls):find('朝向', 1, true))

    local retry_ok = fake.make({ server_studio = true, client_studio = true, rate_limit_once = true })
    assert.are.equal(0, smoke.run(retry_ok, { timeout = 5 }))
  end)
end)
