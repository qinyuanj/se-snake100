local verification = require("tools.verification")

describe("改动集验证计划", function()
  it("编辑、提交与按项执行共用计划，不把深度或未准入专项带入快速层", function()
    local gate = verification.plan({ "server/gate/purchase.lua" })
    assert.are.same({ "static", "unit" }, gate.profiles.edit)
    assert.are.same({ "static", "emmy", "unit", "agnesse", "fixed" }, gate.profiles.precommit)
    assert.are.same({ "static", "emmy" }, verification.plan({ "docs/dst.md" }).profiles.precommit)
    local main = verification.plan({ "docs/dst.md" }, "push")
    assert.are.equal("full", main.domain)
    assert.is_true(main.cold)
    assert.same({ "static", "emmy", "unit", "agnesse", "fixed" }, main.profiles.precommit)
    assert.are.equal("full", verification.plan({ "tests/native/ci_scope_test.lua" }).domain)
    assert.has_error(function() verification.plan({ [1] = "docs/a.md", [3] = "docs/b.md" }) end)
  end)

  it("同一份计划提供单端闭包与真实工具边界，动态依赖显式不可复用", function()
    local client = verification.resolve({ "client/arena_panels/ui_layout.lua" })
    assert.is_table(client.unit["tests/unit/snake/hud_panel_test.lua"])
    assert.is_nil(client.unit["tests/unit/snake/purchase_test.lua"])
    assert.is_nil(client.unit["tests/native/shard_runner_test.lua"])
    assert.is_true(client.agnesse.paths["tools/agnesse/worker.lua"])
    local tools = verification.resolve({ "tools/docs.lua" })
    assert.is_table(tools.unit["tests/native/smoke_test.lua"])
    assert.is_nil(tools.unit["tests/native/ci_scope_test.lua"])
    assert.is_nil(tools.unit["tests/unit/snake/purchase_test.lua"])
    assert.is_true(tools.transport["tests/native/shard_runner_test.lua"])
  end)

  it("默认全域包含私有宿主的传递依赖、规格页和全部固定种子", function()
    local files = verification.resolve({ "server/gate/purchase.lua" })
    assert.is_true(files.agnesse.cases >= 6)
    assert.is_true(files.fixed.cases >= 10)
    for _, group in ipairs({ files.agnesse, files.fixed }) do
      assert.is_false(group.uncertain, group.reason)
      for _, path in ipairs({
        "tests/support/dst_host.lua", "tests/support/host_test_helpers.lua", "tests/support/server_gate_harness.lua",
        "client/gate/api.lua", "server/gate/purchase.lua", "common/arena_messages/api.lua", "common/arena_rules/api.lua",
      }) do
        assert.is_true(group.paths[path], path)
      end
    end
    for _, page in ipairs({ "PaidRevive", "StaleRevive", "CallbackRace", "LeaderboardRetry", "AccountRetry",
      "PurchasePaidQueue" }) do
      assert.is_true(files.agnesse.paths["specs/agnesse/ReviveShop/" .. page .. ".md"], page)
    end
    for _, seed in ipairs({ "paid-revive-exclusive", "paid-revive-old-generation", "paid-revive-old-session",
      "callback-first", "disconnect-first", "leaderboard-retry", "account-before", "account-unknown",
      "late-callback", "unknown-retry" }) do
      assert.is_true(files.fixed.paths["specs/dst/" .. seed .. ".json"], seed)
    end
  end)

  it("空改动取全量，非法路径、必跑缺项及擅改跳过理由不生成有效计划", function()
    assert.are.equal("full", verification.plan({}).domain)
    for _, path in ipairs({ "", "a//b", "./docs/a.md", "../outside", "D:/wrong", "a\nb", "/abs", "a/../b" }) do
      assert.has_error(function() verification.plan({ path }) end)
    end
    local paths = { "server/gate/host.lua" }
    local valid = verification.plan(paths)
    assert.is_true(verification.validate(valid, paths))
    valid.items[3].required = false
    assert.is_false(verification.validate(valid, paths))
    table.remove(valid.items, 1)
    assert.is_false(verification.validate(valid, paths))
    assert.is_false(verification.validate({}, paths))
  end)

  it("按域给出完整必跑项，混合与未知扩大全量，实机按影响叠加", function()
    local cases = {
      { { "docs/design/gameplay-spec.md" }, "docs", "static" },
      { { "client/arena_panels/ui_layout.lua" }, "client",
        "static unit agnesse fixed integration quick core matrix pointer" },
      { { "client/gate/input.lua" }, "client",
        "static unit agnesse fixed integration quick core matrix pointer" },
      { { "common/arena_rules/formulas.lua" }, "shared", "static unit agnesse fixed integration dst load" },
      { { "common/arena_messages/api.lua" }, "shared",
        "static unit agnesse fixed integration dst load quick core matrix pointer" },
      { { "server/gate/purchase.lua" }, "gate",
        "static unit agnesse fixed integration dst mutation quick core matrix pointer" },
      { { "tools/docs.lua" }, "tools", "static unit transport" },
      { { "tools/deploy.lua" }, "tools", "static unit transport quick core matrix pointer" },
      { { "tools/verify.py" }, "full", "static unit agnesse fixed integration dst load transport" },
      { { "specs/agnesse/ReviveShop.md" }, "full", "static unit agnesse fixed integration dst load transport" },
      { { "tests/agnesse/pages/Bridge.md" }, "full", "static unit agnesse fixed integration dst load transport" },
      { { "docs/dst.md", "server/gate/purchase.lua", "client/arena_panels/ui_layout.lua" },
        "full", "static unit agnesse fixed integration dst load transport mutation quick core matrix pointer" },
      { { "unknown.bin" }, "full", "static unit agnesse fixed integration dst load transport quick core matrix pointer" },
    }
    for _, case in ipairs(cases) do
      local plan = verification.plan(case[1])
      assert.are.equal(case[2], plan.domain)
      local required = {}
      for _, item in ipairs(plan.items) do
        assert.is_truthy(item.reason:match("%S"))
        if item.required then required[#required + 1] = item.id end
      end
      assert.are.equal(case[3], table.concat(required, " "), case[1][1])
    end
  end)

  it("实机档位由 device_receipt 的逐档位传递闭包单一真源决定", function()
    local function real_tiers(path)
      local required = {}
      for _, item in ipairs(verification.plan({ path }).items) do
        if item.required and (item.id == "quick" or item.id == "core" or item.id == "matrix" or item.id == "pointer") then
          required[#required + 1] = item.id
        end
      end
      return table.concat(required, " ")
    end
    for _, path in ipairs({ "tools/smoke.lua", "tools/device_lane.lua", "tools/seam.lua" }) do
      assert.are.equal("quick core matrix pointer", real_tiers(path), path)
    end
    assert.are.equal("core", real_tiers("client/test/ui/core_live_playtest.lua"))
    assert.are.equal("matrix", real_tiers("client/test/ui/hud_playtest.lua"))
    assert.are.equal("pointer", real_tiers("tools/pointer_input.ps1"))
  end)
end)
