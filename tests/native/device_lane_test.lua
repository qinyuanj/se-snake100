local lane = require("tools.device_lane")
local seam = require("tools.seam")
local deploy = require("tools.deploy")

describe("实机版本闸门", function()
  local ctx, opts, initial, diff, validation

  before_each(function()
    local root = "tmp/lane-" .. tostring({}):match("%x+$")
    diff = { exit = 0, ok = true, data = { channel = "online", map_id = "arena",
      changelist = { ["only-local"] = {}, ["only-on-map"] = {}, differs = {}, unchanged = 4 } } }
    validation = { exit = 0, ok = true, data = { valid = true } }
    ctx = { root = root, ws = root .. "/host", fs = deploy.default_fs(), changed = function() return {} end, cli = {
      locate = function() return "editor-cli" end, has_project = function() return true end,
      validate = function() return validation end, diff = function() return diff end,
      push = function() error("不可隐式推送") end,
    } }
    for _, path in ipairs({ "client/main.lua", "server/main.lua", "server/_trigger/function_0.lua",
      "common/arena_rules/formulas.lua" }) do
      assert(seam.write_file(root .. "/" .. path, "return 1"))
      assert(seam.write_file(ctx.ws .. "/" .. path, "return 1"))
    end
    for _, tool in ipairs({ "smoke", "device_lane", "device_receipt", "playtest_pointer", "deploy", "editor" }) do
      assert(seam.write_file(root .. "/tools/" .. tool .. ".lua", "return 1"))
    end
    assert(seam.write_file(root .. "/data/CustomAsset.lua", "return {}"))
    assert(seam.write_file(ctx.ws .. "/data/CustomAsset.lua", "return {}"))
    initial = { map_id = "arena", is_se_mode = true, cli_build = { version = "0.24.1", sdk_version = "10.0.404" },
      in_game_runtime = false, editor_state = "idle", play_session = "last" }
    opts = { expect_mode = "prod", tier = "quick" }
  end)

  after_each(function() assert(seam.remove(ctx.root)) end)

  it("逐字节一致且在线校验通过才允许运行，不覆盖脏宿主或地图", function()
    local function prepare() return lane.verify(ctx, opts, initial) end
    assert.is_true(prepare().editor_verified)
    validation.data.valid = false
    assert.has_error(prepare)
    validation.data.valid, diff.data.channel = true, "offline"
    assert.has_error(prepare)
    diff.data.channel, diff.data.map_id = "online", "other"
    assert.has_error(prepare)
    diff.data.map_id, diff.data.changelist.differs = "arena", { "client/main.lua" }
    assert.has_error(prepare)
    diff.data.changelist.differs = {}
    local host = ctx.ws .. "/client/main.lua"
    assert(seam.write_file(host, "return 2"))
    assert.has_error(prepare)
    assert.are.equal("return 2", seam.read_file(host))
    assert(seam.write_file(host, "return 1"))
    assert(seam.write_file(ctx.ws .. "/data/CustomAsset.lua", "return { other = 1 }"))
    assert.has_error(prepare)
  end)

  it("热调仅复用本机已核验的同版会话；纯公式虽不冲掉回执也不能热用旧代码", function()
    local function prepare() return lane.verify(ctx, opts, initial) end
    opts.no_restart = true
    local version = prepare()
    local evidence = ctx.root .. "/evidence/first"
    version.complete(evidence, { play_session = "fresh", purpose = "tuning" }, "{}")
    assert.is_false(seam.exists(evidence .. "/receipt.json"))
    initial.in_game_runtime, initial.editor_state = true, "playing"
    assert.has_error(prepare)
    initial.play_session = "fresh"
    assert.is_true(prepare().editor_verified)
    for _, base in ipairs({ ctx.root, ctx.ws }) do
      assert(seam.write_file(base .. "/common/arena_rules/formulas.lua", "return 2"))
    end
    assert.has_error(prepare)
    initial.in_game_runtime, initial.editor_state = false, "idle"
    local running = prepare()
    assert(seam.write_file(ctx.root .. "/tools/smoke.lua", "return 2"))
    assert.has_error(function() running.complete(evidence, { play_session = "next", purpose = "tuning" }, "{}") end)
  end)

  it("快车道先查变更，拒绝脏地图；仅推送部署产生的精确差异并复核", function()
    local host = ctx.ws .. "/client/main.lua"
    local source = ctx.root .. "/client/main.lua"
    local function prepare() return lane.verify(ctx, opts, initial) end
    opts.no_restart, opts.fast, opts.apply = true, true, true
    ctx.changed = function() return { "client/main.lua" } end
    assert(seam.write_file(source, "return undeclared_global"))
    local ok, err = pcall(prepare)
    assert.is_false(ok)
    assert.matches("client/main.lua", tostring(err), 1, true)
    assert.are.equal("return 1", seam.read_file(host))
    assert(seam.write_file(source, "return 2"))
    diff.data.changelist.differs = { "client/main.lua" }
    assert.has_error(prepare)
    assert.are.equal("return 1", seam.read_file(host))
    local pushed, reviewed = false, false
    ctx.cli.diff = function()
      local pending = not pushed and seam.read_file(host) == "return 2"
      diff.data.changelist.differs = pending and { { path = "client/main.lua" } } or {}
      return diff
    end
    ctx.review = function() reviewed = true; return true end
    ctx.cli.push = function()
      assert.is_true(reviewed)
      pushed = true
      return { exit = 0, ok = true, data = { deletions_skipped = {} } }
    end
    assert.is_true(prepare().editor_verified)
    assert.is_true(pushed)
    assert.are.equal("return 2", seam.read_file(host))
  end)
end)
