local device = require("tools.device_receipt")
local smoke = require("tools.smoke")
local seam = require("tools.seam")
local json = require("dkjson")
local sha256 = require("tools.sha256")

describe("实机内容与回执", function()
  local root, opts, environment

  local function write(path, body)
    seam.ensure_dir(root .. "/" .. path:match("^(.+)/"))
    assert(seam.write_file(root .. "/" .. path, body))
  end

  local function passing(content, session)
    return {
      schema = "se-snake100.smoke-report/v1", status = "passed", ok = true, passed = 3, failed = 0,
      tier = content.tier, mode = { server_is_studio = true, client_is_studio = true },
      gm_boundary = content.tier == "quick" and { ok = true } or nil,
      summary = { errorCount = 0, warningCount = 0 }, editor_verified = true, purpose = "acceptance",
      previous_session = "old", play_session = session, final_session = session, content_digest = content.digest,
      probe = content.probe, map_id = content.map_id, editor_cli = content.editor_cli, sdk_version = content.sdk_version,
      viewport = content.viewport, trace = { playSession = session, windowComplete = true,
        freshness = { hasRunBegin = true }, summary = { errorCount = 0, warningCount = 0 } },
    }
  end

  before_each(function()
    root = "tmp/device-" .. tostring({}):match("%x+$")
    environment = { map_id = "arena", editor_cli = "0.24.1", sdk_version = "10.0.404", viewport = "4:3/1185x889" }
    opts = assert(smoke.parse_args({}))
    write("client/main.lua", 'require("client.gate.api")')
    write("client/gate/api.lua", 'require("client.view.visual_config")')
    write("client/view/visual_config.lua", 'require("client.assets")')
    write("client/assets.lua", "return 42")
    write("server/main.lua", 'require("common.rules")')
    write("server/_trigger/function_0.lua", "return {}")
    write("common/rules.lua", 'require("common.protocol"); require("common.arena_rules.formulas")')
    write("common/protocol.lua", "return 1")
    write("common/arena_rules/formulas.lua", "return 2")
    write("tools/seam.lua", "return {}")
    write("tools/playtest_pointer.lua", 'require("tools.seam")')
    write("tools/smoke.lua", 'require("tools.seam"); require("tools.playtest_pointer")')
    write("tools/device_receipt.lua", 'require("tools.seam")')
    write("tools/device_lane.lua", 'require("tools.seam"); require("tools.device_receipt"); '
      .. 'require("tools.deploy"); require("tools.editor")')
    write("tools/deploy.lua", 'require("tools.seam")')
    write("tools/editor.lua", 'require("tools.seam")')
    write("data/CustomAsset.lua", "return { model = 5 }")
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
    for _, path in ipairs({ "client/assets.lua", "common/protocol.lua", "tools/smoke.lua", "tools/seam.lua",
      "tools/playtest_pointer.lua", "tools/device_receipt.lua",
      "client/view/visual_config.lua", "client/gate/api.lua", "common/rules.lua", "data/CustomAsset.lua",
      "tools/device_lane.lua", "tools/deploy.lua", "tools/editor.lua" }) do
      local original = assert(seam.read_file(root .. "/" .. path))
      write(path, original .. "\n")
      assert.are_not.equal(baseline, digest(), path)
      write(path, original)
    end
    write("server/_trigger/function_new.lua", "return {}")
    assert.are_not.equal(baseline, digest())
    write("common/rules.lua", "return require(path)")
    assert.has_error(digest)
  end)

  it("按探针绑定画幅、商品目录、地图和脚本，不串用其他档位", function()
    local function digest() return device.content(root, opts, environment).digest end
    local baseline = digest()
    opts.release_check = true
    assert.are_not.equal(baseline, digest())
    opts.release_check, environment.map_id = false, "other"
    assert.are_not.equal(baseline, digest())
    environment.map_id, environment.viewport = "arena", "4:3/1024x768"
    assert.are_not.equal(baseline, digest())
    local with_viewport = digest()
    environment.viewport = "Free/1280x720"
    assert.are_not.equal(with_viewport, digest())
    opts = assert(smoke.parse_args({ "--tier", "matrix", "--scenes", "hud" }))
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
    opts = assert(smoke.parse_args({ "--tier", "core" }))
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

  it("从原始报告重建正式回执，独立核对可信运行或授权复核", function()
    local content = device.content(root, opts, environment)
    local report = json.encode(passing(content, "new"))
    local receipt = device.issue(content, report)
    local authority = { kind = "run", id = "record-42", actor = "station", submitter = "author",
      receipt_sha256 = sha256.hex(receipt), sessions = { "new" } }
    local function verify()
      return device.verify(root, {}, environment, receipt, report, authority)
    end
    assert.is_true(verify())
    authority.kind = "review"
    assert.is_true(verify())
    authority.actor = "AUTHOR"
    assert.is_nil(verify())
    authority.actor, authority.kind = "station", "self"
    assert.is_nil(verify())
    authority.kind, authority.sessions = "run", { "old" }
    assert.is_nil(verify())
    authority.sessions, authority.receipt_sha256 = { "new" }, "other"
    assert.is_nil(verify())
    authority.receipt_sha256 = sha256.hex(receipt)
    report = report .. " "
    assert.is_nil(verify())
    report = report:sub(1, -2)
    write("common/protocol.lua", "return 6")
    assert.is_nil(verify())
    write("common/protocol.lua", "return 1")
    assert.is_true(verify())
    authority = nil
    assert.is_nil(verify())
    receipt = nil
    assert.is_nil(verify())
  end)

  it("正式签发与独立核验都拒绝缺失 SDK 版本和未完成的运行窗口", function()
    local content = device.content(root, opts, environment)
    local report = passing(content, "new")
    local raw = json.encode(report)
    local receipt = device.issue(content, raw)
    local authority = { kind = "run", id = "record-42", actor = "station", submitter = "author",
      receipt_sha256 = sha256.hex(receipt), sessions = { "new" } }
    for _, invalid in ipairs({ false, "", "   " }) do
      local broken = { map_id = environment.map_id, editor_cli = environment.editor_cli,
        viewport = environment.viewport, sdk_version = invalid ~= false and invalid or nil }
      assert.has_error(function() device.content(root, opts, broken) end)
      assert.is_nil(device.verify(root, {}, broken, receipt, raw, authority))
    end
    for _, alter in ipairs({
      function(value) value.runWindowComplete = false end,
      function(value) value.windowComplete = false end,
      function(value) value.windowComplete, value.runWindowComplete = true, false end,
    }) do
      local changed = passing(content, "new")
      alter(changed.trace)
      local changedRaw = json.encode(changed)
      assert.has_error(function() device.issue(content, changedRaw) end)
      local ok, reason = device.verify(root, {}, environment, receipt, changedRaw, authority)
      assert.is_nil(ok)
      assert.matches("原始日志", reason)
    end
  end)

  it("即使有来源也拒绝缺失、旧会话、错配、热调、未校验和空断言", function()
    local content = device.content(root, opts, environment)
    local report = passing(content, "new")
    local raw = json.encode(report)
    local receipt = device.issue(content, raw)
    local authority = { kind = "run", id = "record-42", actor = "station", submitter = "author",
      receipt_sha256 = sha256.hex(receipt), sessions = { "new" } }
    local function check(args, bytes)
      return device.verify(root, args, environment, bytes, raw, authority)
    end
    local base = {}
    assert.is_true(check(base, receipt))
    assert.is_nil(check(base, nil))
    for _, flag in ipairs({ "--no-restart", "--release-check", "--allow-warnings", "--screenshot" }) do
      assert.is_nil(check({ flag }, receipt), flag)
    end
    for field, invalid in pairs({ previous_session = "new", final_session = "other", play_session = "",
      tier = "core", editor_verified = false, purpose = "tuning", status = "skipped", passed = 0,
      failed = 1, viewport = "Free/640x480", probe = "other", gm_boundary = { ok = false },
      mode = { server_is_studio = false, client_is_studio = true } }) do
      local value = report[field]
      report[field] = invalid
      assert.has_error(function() device.issue(content, json.encode(report)) end, nil, field)
      report[field] = value
    end
    local legacy_mode = passing(content, "new")
    legacy_mode.mode = { server_gm_enabled = true, client_gm_enabled = true }
    local legacy_mode_raw = json.encode(legacy_mode)
    assert.has_error(function() device.issue(content, legacy_mode_raw) end)
    local ok_legacy_mode, reason_legacy_mode = device.verify(root, {}, environment, receipt, legacy_mode_raw, authority)
    assert.is_nil(ok_legacy_mode)
    assert.matches("运行模式错配", reason_legacy_mode)

    local legacy_boundary = passing(content, "new")
    legacy_boundary.gm_boundary = nil
    legacy_boundary.prod_boundary = { ok = true }
    local legacy_boundary_raw = json.encode(legacy_boundary)
    assert.has_error(function() device.issue(content, legacy_boundary_raw) end)
    local ok_legacy_boundary, reason_legacy_boundary =
      device.verify(root, {}, environment, receipt, legacy_boundary_raw, authority)
    assert.is_nil(ok_legacy_boundary)
    assert.matches("主通道 GM 边界", reason_legacy_boundary)
    report.trace.playSession = "old"
    assert.has_error(function() device.issue(content, json.encode(report)) end)
  end)

  it("逐轮验收画幅与场景，缺轮或复用会话不可签收", function()
    opts = assert(smoke.parse_args({ "--tier", "matrix", "--scenes", "hud" }))
    write("client/test/ui/hud_playtest.lua", "return 1")
    local content = device.content(root, opts, environment)
    local report = passing(content)
    local first, second = passing(content, "a"), passing(content, "b")
    first.viewport, second.viewport = "4x3", "1280x720"
    first.scene, second.scene = "hud", "hud"
    first.stop_ok, second.stop_ok = true, true
    first.final_logs_ok, second.final_logs_ok = true, true
    report.rounds = { first, second }
    local function issue() return device.issue(content, json.encode(report)) end
    local _, sessions = issue()
    assert.are.same({ "a", "b" }, sessions)
    second.viewport = "4x3"
    assert.has_error(issue)
    second.viewport, second.play_session, second.final_session = "1280x720", "a", "a"
    assert.has_error(issue)
    report.rounds[2] = nil
    assert.has_error(issue)
  end)

  it("仅独立人工复核可签收已通过的指针档", function()
    opts = assert(smoke.parse_args({ "--tier", "pointer" }))
    write("tools/playtest_pointer.lua", "return 1")
    write("tools/pointer_input.ps1", "echo 1")
    local content = device.content(root, opts, environment)
    local report = passing(content, "new")
    report.pointer = { status = "passed", final_logs_ok = true, mode = report.mode }
    local raw = json.encode(report)
    local receipt = device.issue(content, raw)
    local authority = { kind = "run", id = "record-42", actor = "station", submitter = "author",
      receipt_sha256 = sha256.hex(receipt), sessions = { "new" } }
    local function verify()
      return device.verify(root, { "--tier", "pointer" }, environment, receipt, raw, authority)
    end
    assert.is_nil(verify())
    authority.kind = "review"
    assert.is_true(verify())
  end)
end)
