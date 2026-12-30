local Dst = require("tests.support.dst")
local Fixed = require("tests.support.dst_fixed")

local function interleave(entry)
  return coroutine.create(function()
    return Fixed.run(entry, function() coroutine.yield() end)
  end)
end

describe("DST 反例回流", function()
  it("档案、榜单及付费复活的固定种子共享账号名但不共享场景状态", function()
    local entries, workers, results = Fixed.plan(), {}, {}
    for _, entry in ipairs(entries) do workers[entry.id] = interleave(entry) end
    local pending = #entries
    while pending > 0 do
      for _, entry in ipairs(entries) do
        local worker = workers[entry.id]
        if worker then
          local ok, trace = coroutine.resume(worker)
          assert.is_true(ok, tostring(trace))
          if coroutine.status(worker) == "dead" then
            results[entry.id], workers[entry.id], pending = trace, nil, pending - 1
          end
        end
      end
    end
    for index = #entries, 1, -1 do
      local entry = entries[index]
      local actual = results[entry.id]
      assert.is_false(actual.failure_id, entry.id)
      assert.are.equal(entry.assertions, actual.assertions, entry.id)
      assert.are.same(Fixed.run(entry), actual, entry.id)
    end
  end)

  it("固定双序只交换同刻的断线与原玩家回调，重连后重放仍只写一次", function()
    local traces = {}
    for _, entry in ipairs(Fixed.plan("persistence")) do
      if entry.id == "callback-first" or entry.id == "disconnect-first" then
        local trace = Fixed.run(entry)
        assert.is_false(trace.failure_id)
        traces[entry.id] = trace.observations
      end
    end
    local function verify(id, first, second)
      local steps = assert(traces[id], id)
      assert.are.same({ 10, 10, first, second }, { steps[4].at_ms, steps[5].at_ms, steps[4].op, steps[5].op })
      assert.are.same({ "callback", true, 1 }, { steps[7].op, steps[7].online, steps[7].writes })
    end
    verify("callback-first", "callback", "disconnect")
    verify("disconnect-first", "disconnect", "callback")
  end)

  it("同账号固定回归逆序与逐步交错均保留各自时钟、档案、随机流和宿主", function()
    local entries = {}
    for _, entry in ipairs(Fixed.plan("revive-shop")) do entries[entry.id] = entry end
    local late, retry = entries["late-callback"], entries["unknown-retry"]
    local function launch(entry)
      return coroutine.wrap(function()
        return Fixed.run(entry, function() coroutine.yield() end)
      end)
    end
    local first, second = launch(late), launch(retry)
    for _ = 1, 4 do first(); second() end
    local delayed, retried = first(), second()
    assert.are.same(Fixed.run(retry), retried)
    assert.are.same(Fixed.run(late), delayed)
    assert.are.equal(delayed.initial.account_id, retried.initial.account_id)
    assert.are_not.equal(delayed.nonce, retried.nonce)
    assert.are_not.equal(delayed.observations[1].request_id, retried.observations[1].request_id)
    local paid, recovered = delayed.observations[4], retried.observations[4]
    assert.are.same({ false, 15001, 0, 1, 2 }, { delayed.failure_id, paid.at_ms, paid.SIZE, paid.SPEED, paid.receipts })
    assert.are.same({ false, 3, 1, 0, 1 }, { retried.failure_id, recovered.at_ms, recovered.SIZE, recovered.SPEED, recovered.receipts })
    assert.are.equal("UNKNOWN", retried.observations[3].updates[1].outcome)
  end)

  it("不能把多开面板缩成没开面板，即便失败标识相同", function()
    local trace = Dst.run({
      seed = 199, initial = { account_id = "panels", revives = 6 },
      events = {
        { at_ms = 0, op = "buy", product = "SIZE" },
        { at_ms = 1, op = "observe" },
        { at_ms = 2, op = "buy", product = "SPEED" },
        { at_ms = 3, op = "expect", id = "single", field = "panels", value = 1 },
      },
    })
    assert.are.equal(2, trace.observations[4].panels)
    local reduced = Dst.shrink(trace)
    assert.are.same({ "expect:single:panels", 3, 2 },
      { reduced.failure_id, #reduced.events, reduced.observations[#reduced.choices].panels })
    assert.are.same(trace, Dst.replay(trace))
  end)
end)
