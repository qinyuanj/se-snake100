-- 客户端 UI 布局公共工具纯规则单测（源码复用静态守卫归位于 tests/native/ui_contract_guard_test.lua）。
local LayoutUtil = require("client.arena_panels.api").LayoutUtil

describe("client.arena_panels 布局公共工具", function()
  it("分辨率校验接受小于 1 的有限正数且拒绝数字字符串", function()
    for _, c in ipairs({ { 0.5, true }, { "1920", false } }) do
      assert.are.equal(c[2], LayoutUtil.valid_resolution(c[1]))
    end
  end)

  it("scaled_font 的最小字号钳制、四舍五入与上下缩放输出符合独立字面期望", function()
    local cases = {
      { 16, 0.55, 12, 12 }, { 16, 0.5, 12, 12 }, { 16, 1, 12, 16 }, { 16, 2 / 3, 12, 12 },
      { 20, 2 / 3, 12, 13 }, { 24, 1.25, 12, 30 }, { 24, 1.35, 12, 32 }, { 20, 0.6, 14, 14 },
    }
    for _, c in ipairs(cases) do
      assert.are.equal(c[4], LayoutUtil.scaled_font(c[1], c[2], c[3]))
    end
  end)
end)
