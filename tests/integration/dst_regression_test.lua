local Dst = require("tests.support.dst")

describe("DST 反例回流", function()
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
