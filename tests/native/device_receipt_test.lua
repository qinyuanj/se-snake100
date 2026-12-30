local device = require("tools.device_receipt")
local smoke = require("tools.smoke")
local seam = require("tools.seam")

describe("实机内容与回执", function()
  local root, opts, environment

  local function write(path, body)
    seam.ensure_dir(root .. "/" .. path:match("^(.+)/"))
    assert(seam.write_file(root .. "/" .. path, body))
  end

  before_each(function()
    root = "tmp/device-" .. tostring({}):match("%x+$")
    environment = { map_id = "arena", editor_cli = "0.24.1" }
    opts = assert(smoke.parse_args({ "--expect-mode", "dev" }))
    write("client/main.lua", 'require("client.gate.api")')
    write("client/gate/api.lua", 'require("client.view.visual_config")')
    write("client/view/visual_config.lua", 'require("client.assets")')
    write("client/assets.lua", "return 42")
    write("server/main.lua", 'require("common.rules")')
    write("server/_trigger/function_0.lua", "return {}")
    write("common/rules.lua", 'require("common.protocol"); require("common.arena_rules.formulas")')
    write("common/protocol.lua", "return 1")
    write("common/arena_rules/formulas.lua", "return 2")
    write("tools/smoke.lua", "return {}")
  end)

  after_each(function() assert(seam.remove(root)) end)

  it("闭包跨端追踪间接资产、规则、协议与宿主，但隔离纯公式和无关输入", function()
    local function digest() return device.content(root, opts, environment).digest end
    local baseline = digest()
    write("docs/intro.md", "文档")
    write("tests/unit/example.lua", "return 3")
    write("common/arena_rules/formulas.lua", "return 4")
    write("client/test/ui/core_live_playtest.lua", "return 5")
    assert.are.equal(baseline, digest())
    for _, path in ipairs({ "client/assets.lua", "common/protocol.lua", "tools/smoke.lua",
      "client/view/visual_config.lua", "client/gate/api.lua", "common/rules.lua" }) do
      local original = assert(seam.read_file(root .. "/" .. path))
      write(path, original .. "\n")
      assert.are_not.equal(baseline, digest(), path)
      write(path, original)
    end
    write("common/rules.lua", "return require(path)")
    assert.has_error(digest)
  end)

  it("按探针绑定画幅、构建、商品目录、地图和脚本，不串用其他档位", function()
    local function digest() return device.content(root, opts, environment).digest end
    local baseline = digest()
    opts.release_check = true
    assert.are_not.equal(baseline, digest())
    opts.release_check, opts.expect_mode = false, "prod"
    assert.are_not.equal(baseline, digest())
    opts.expect_mode, environment.map_id = "dev", "other"
    assert.are_not.equal(baseline, digest())
    opts = assert(smoke.parse_args({ "--tier", "matrix", "--expect-mode", "dev", "--scenes", "hud" }))
    write("client/test/ui/hud_playtest.lua", "return require('client.test.ui.helpers')")
    write("client/test/ui/helpers.lua", "return 1")
    local matrix = digest()
    write("client/test/ui/color_playtest.lua", "return 1")
    assert.are.equal(matrix, digest())
    write("client/test/ui/helpers.lua", "return 2")
    assert.are_not.equal(matrix, digest())
    local updated = digest()
    opts.viewports = smoke.parse_viewports("640x480")
    assert.are_not.equal(updated, digest())
    opts = assert(smoke.parse_args({ "--tier", "core", "--expect-mode", "dev" }))
    assert.has_error(digest)
    write("client/test/ui/core_live_playtest.lua", "return 1")
    assert.are_not.equal(updated, digest())
    opts.tier = "pointer"
    write("tools/playtest_pointer.lua", "return 1")
    write("tools/pointer_input.ps1", "echo 1")
    local pointer = digest()
    write("tools/pointer_input.ps1", "echo 2")
    assert.are_not.equal(pointer, digest())
  end)
end)
