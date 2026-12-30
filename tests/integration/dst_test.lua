local Dst = require("tests.support.dst")

local function scenario(events, choices, seed)
  return {
    seed = seed or 197, initial = { account_id = "same-account", revives = 6 },
    events = events, choices = choices,
  }
end

describe("交易确定性模拟", function()
  it("同刻按显式候选序号选择先付款或先开窗；不指定时由种子裁决", function()
    local events = {
      { at_ms = 0, op = "buy", product = "SIZE" },
      { at_ms = 0, op = "pay", product = "SIZE" },
    }
    local paid = Dst.run(scenario(events, { 1 }))
    local early = Dst.run(scenario(events, { 2 }))
    assert.are.same({ 1, 1 }, paid.choices)
    assert.are.same({ 2, 1 }, early.choices)
    assert.are.equal(1, paid.observations[2].SIZE)
    assert.are.equal(0, early.observations[2].SIZE)
    assert.are.same(paid, Dst.run(paid))
    local sampled = Dst.run(scenario(events))
    assert.are.same(sampled, Dst.run(scenario(events)))
    assert.are_not.same(sampled.choices, Dst.run(scenario(events, nil, 1024)).choices)
  end)

  it("延迟到账后重复付款只写一次，使用真实客户端请求标识与商店回执", function()
    local trace = Dst.run(scenario({
      { at_ms = 0, op = "buy", product = "SIZE" },
      { at_ms = 20, op = "pay", product = "SIZE" },
      { at_ms = 30, op = "pay", product = "SIZE" },
    }))
    assert.is_false(trace.failure_id)
    local first, paid, duplicate = table.unpack(trace.observations)
    assert.matches("^c%d+%-1%-purchase%-3$", first.request_id)
    assert.are.same({ 1, 0, 0 }, { first.panels, first.receipts, first.SIZE })
    assert.are.same({ 20, 1, true, first.request_id }, { paid.at_ms, paid.SIZE, paid.ok, paid.receipt_id })
    assert.are.same({ 1, 1, 1 }, { duplicate.SIZE, duplicate.writes, duplicate.receipts })
  end)
end)
