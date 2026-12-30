local Dst = require("tests.support.dst")
local Fixed = require("tests.support.dst_fixed")

describe("DST 反例回流", function()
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
