local verification = require("tools.verification")

describe("改动集验证计划纯路由", function()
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

  it("纯隔离路由组合：纯文档、非核心工具与未知路径不展开仓库依赖", function()
    local function required(paths)
      local ids = {}
      for _, item in ipairs(verification.plan(paths).items) do
        if item.required then ids[#ids + 1] = item.id end
      end
      return table.concat(ids, " ")
    end
    assert.are.equal("static", required({ "docs/design/gameplay-spec.md" }))
    assert.are.equal("static unit transport", required({ "tools/docs.lua" }))
    assert.are.equal("static unit agnesse fixed integration dst load transport quick core matrix pointer",
      required({ "unknown.bin" }))
  end)
end)
