local Dst = require("tests.support.dst")

local function scenario(events, choices, seed)
  return {
    seed = seed or 197, initial = { account_id = "same-account", revives = 6 },
    events = events, choices = choices,
  }
end

describe("交易确定性模拟", function()
  it("自动复活触发的档案写入由模拟器恢复，不向场景调用方泄漏让出", function()
    local trace = Dst.run(scenario({
      { at_ms = 0, op = "store", outcome = "OK", pause_ms = 5 },
      { at_ms = 8100, op = "observe" },
    }))
    local tick, resumed = trace.observations[2], trace.observations[3]
    assert.are.same({ 5, 0 }, { tick.clock_yield_ms, tick.writes })
    assert.are.same({ "resume_clock", 8105, 1 }, { resumed.op, resumed.at_ms, resumed.writes })
  end)

  it("断言失败绑定业务标识而非步号，回放拒绝同标识但观察已漂移的轨迹", function()
    local spec = scenario({
      { at_ms = 0, op = "buy", product = "SIZE", drop = true },
      { at_ms = 1, op = "expect", id = "before", field = "SIZE", value = 0 },
      { at_ms = 2, op = "expect", id = "opened", field = "panels", value = 1 },
    })
    local original = Dst.run(spec)
    assert.are.same({ 1, 197, "same-account", 2, "expect:opened:panels" }, {
      original.version, original.seed, original.initial.account_id, original.assertions, original.failure_id,
    })
    assert.are.same(original, Dst.replay(original))
    table.remove(spec.events, 2)
    assert.are.equal(original.failure_id, Dst.run(spec).failure_id)
    assert.are.equal(3, #original.events)
    original.observations[1].panels = 9
    assert.has_error(function() Dst.replay(original) end, "调度轨迹不一致: observations")
  end)

  it("同名账号的两个场景逐步交错与逆序独跑，时钟、随机流、宿主和档案均隔离", function()
    local function purchase(seed, product, delay)
      return scenario({
        { at_ms = 0, op = "buy", product = product },
        { at_ms = 1, op = "pay", product = product, delay_ms = delay },
        { at_ms = 50, op = "observe" },
      }, nil, seed)
    end
    local left, right = purchase(197, "SIZE", 10), purchase(199, "SPEED", 20)
    local interleaved = {}
    local function spawn(spec)
      return coroutine.wrap(function()
        return Dst.run(spec, function(step)
          interleaved[#interleaved + 1] = spec.seed .. ":" .. step
          coroutine.yield()
        end)
      end)
    end
    local first, second = spawn(left), spawn(right)
    for _ = 1, 4 do first(); second() end
    assert.are.same({ "197:1", "199:1", "197:2", "199:2", "197:3", "199:3", "197:4", "199:4" }, interleaved)
    local actual_left, actual_right = first(), second()
    assert.are.same(Dst.run(right), actual_right)
    assert.are.same(Dst.run(left), actual_left)
    assert.are_not.equal(actual_left.nonce, actual_right.nonce)
    assert.are_not.equal(actual_left.observations[1].request_id, actual_right.observations[1].request_id)
    local size, speed = actual_left.observations[3], actual_right.observations[3]
    assert.are.same({ 11, 1, 0, 21, 0, 1 }, { size.at_ms, size.SIZE, size.SPEED, speed.at_ms, speed.SIZE, speed.SPEED })
  end)

  it("虚拟心跳越过支付窗口，保留同一步内超时和迟到成功两条回执", function()
    local trace = Dst.run(scenario({
      { at_ms = 0, op = "buy", product = "SIZE" },
      { at_ms = 15001, op = "pay", product = "SIZE" },
    }))
    local request = trace.observations[1].request_id
    local paid = trace.observations[2]
    assert.are.same({
      { request_id = request, ok = false, reason = "purchase_timeout" },
      { request_id = request, ok = true },
    }, paid.received)
  end)

  it("断线重连切换客户端会话，旧玩家的迟到付款仍归原订单", function()
    local trace = Dst.run(scenario({
      { at_ms = 0, op = "buy", product = "SIZE" },
      { at_ms = 1, op = "pay", product = "SIZE", delay_ms = 10 },
      { at_ms = 2, op = "disconnect" },
      { at_ms = 3, op = "reconnect" },
      { at_ms = 4, op = "buy", product = "SPEED", drop = true },
    }))
    local history = trace.observations
    assert.is_false(history[3].online)
    assert.is_true(history[4].online)
    assert.matches("%-2%-purchase%-3$", history[5].request_id)
    assert.are.same({ 11, 1, 1 }, { history[6].at_ms, history[6].SIZE, history[6].writes })
  end)

  it("延迟的指令保留原请求标识，后发先至；丢包不触达宿主", function()
    local trace = Dst.run(scenario({
      { at_ms = 0, op = "buy", product = "SIZE", delay_ms = 20 },
      { at_ms = 1, op = "buy", product = "SPEED" },
      { at_ms = 2, op = "pay", product = "SPEED", delay_ms = 8 },
      { at_ms = 510, op = "buy", product = "SIZE", drop = true },
    }))
    local sent, fast, pending, callback, late, dropped = table.unpack(trace.observations)
    assert.are.same({ 0, 1, 0 }, { sent.panels, fast.panels, pending.receipts })
    assert.are.same({ "callback", 10, fast.request_id, 1 },
      { callback.op, callback.at_ms, callback.receipt_id, callback.SPEED })
    assert.are.same({ "deliver", 20, sent.request_id }, { late.op, late.at_ms, late.request_id })
    assert.is_true(dropped.dropped)
    assert.are.equal(late.panels, dropped.panels)
  end)

  it("写入让出后，在同刻另一付款之前或之后恢复，队列可见状态不同", function()
    local events = {
      { at_ms = 0, op = "buy", product = "SIZE" },
      { at_ms = 1, op = "buy", product = "SPEED" },
      { at_ms = 2, op = "store", outcome = "OK", pause_ms = 10 },
      { at_ms = 3, op = "pay", product = "SIZE" },
      { at_ms = 13, op = "pay", product = "SPEED" },
    }
    local queued = Dst.run(scenario(events, { 1, 1, 1, 1, 1 }))
    local resumed = Dst.run(scenario(events, { 1, 1, 1, 1, 2 }))
    local blocked, second, last = table.unpack(queued.observations, 4)
    assert.are.same({ 10, 0, 0 }, { blocked.yield_ms, blocked.writes, second.receipts })
    assert.are.same({ "resume", 4, 13, 2, 1, 1 }, { last.op, last.event, last.at_ms, last.receipts, last.SIZE, last.SPEED })
    local early = resumed.observations[5]
    assert.are.same({ "resume", 1, 1, 0 }, { early.op, early.receipts, early.SIZE, early.SPEED })
    assert.are.equal(2, resumed.observations[6].receipts)
    assert.are.same(queued, Dst.run(queued))
  end)

  it("写前失败不落账，写后超时已落账；真实重试不重复升级", function()
    local trace = Dst.run(scenario({
      { at_ms = 0, op = "buy", product = "SIZE" },
      { at_ms = 1, op = "store", outcome = "BEFORE" },
      { at_ms = 2, op = "store", outcome = "UNKNOWN" },
      { at_ms = 3, op = "pay", product = "SIZE" },
    }))
    local paid = trace.observations[4]
    assert.are.same({
      { outcome = "BEFORE", SIZE = 0, SPEED = 0 },
      { outcome = "UNKNOWN", SIZE = 1, SPEED = 0 },
      { outcome = "OK", SIZE = 1, SPEED = 0 },
    }, paid.updates)
    assert.are.same({ 1, 3, 1, true }, { paid.SIZE, paid.writes, paid.receipts, paid.ok })
  end)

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

  it("合法场景的运行期异常保留失败前轨迹、错误文本与稳定失败标识并可回放", function()
    local spec = scenario({
      { at_ms = 0, op = "expect", id = "online-ok", field = "online", value = true },
      { at_ms = 1, op = "expect", id = "unmarked-entity", field = "same_entity", value = true },
    })
    local trace = Dst.run(spec)
    assert.are.same({ "error:unmarked-entity:same_entity", 1 },
      { trace.failure_id, trace.assertions })
    assert.matches("没有已标记的实体", trace.error, 1, true)
    assert.are.same({ 2, 2 }, { #trace.events, #trace.choices })
    assert.are.equal(2, #trace.observations)
    assert.are.equal(true, trace.observations[1].online)
    assert.are.same(trace, Dst.run(spec))
    assert.are.same(trace, Dst.replay(trace))
    table.remove(spec.events, 2)
    assert.are_not.equal(trace.failure_id, Dst.run(spec).failure_id)
  end)
end)
