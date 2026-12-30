local verification = require("tools.verification")

describe("改动集验证计划", function()
  it("按域给出完整必跑项，混合与未知扩大全量，实机按影响叠加", function()
    local cases = {
      { { "docs/design/gameplay-spec.md" }, "docs", "static" },
      { { "client/arena_panels/ui_layout.lua" }, "client", "static unit agnesse fixed integration quick matrix" },
      { { "client/gate/input.lua" }, "client", "static unit agnesse fixed integration quick core pointer" },
      { { "common/arena_rules/formulas.lua" }, "shared", "static unit agnesse fixed integration dst load" },
      { { "common/arena_messages/api.lua" }, "shared", "static unit agnesse fixed integration dst load core" },
      { { "server/gate/purchase.lua" }, "gate", "static unit agnesse fixed integration dst mutation quick" },
      { { "tools/docs.lua" }, "tools", "static unit transport" },
      { { "tools/deploy.lua" }, "tools", "static unit transport quick" },
      { { "tools/verify.py" }, "full", "static unit agnesse fixed integration dst load transport" },
      { { "specs/agnesse/ReviveShop.md" }, "full", "static unit agnesse fixed integration dst load transport" },
      { { "docs/dst.md", "server/gate/purchase.lua", "client/arena_panels/ui_layout.lua" },
        "full", "static unit agnesse fixed integration dst load transport mutation quick matrix" },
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
end)
