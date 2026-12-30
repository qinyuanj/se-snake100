local graph = require("tools.ci_scope")
local seam = require("tools.seam")
local sha256 = require("tools.sha256")
local json = require("dkjson")

local M = {}
local FORMULAS = "common/arena_rules/formulas.lua"
local TOOLS = { "tools/smoke.lua", "tools/device_lane.lua", "tools/device_receipt.lua",
  "tools/playtest_pointer.lua", "tools/deploy.lua", "tools/editor.lua" }

function M.asset_exports(root)
  local files = {}
  for _, name in ipairs(assert(seam.list_files(root .. "/data"), "缺少地图导出快照")) do
    if name:match("%.lua$") then files[#files + 1] = "data/" .. name end
  end
  assert(#files > 0, "地图导出快照为空")
  return files
end

local function matrix_scenes(root)
  local names = {}
  for _, name in ipairs(assert(seam.list_files(root .. "/client/test/ui"), "缺少 UI 试玩目录")) do
    local scene = name:match("^([%w_]+)_playtest%.lua$")
    if scene and scene ~= "core_live" then names[#names + 1] = scene end
  end
  table.sort(names)
  assert(#names > 0, "缺少 UI 试玩场景")
  return names
end

local function tier_entries(root, tier, scenes)
  local entries, extras = {}, {}
  for _, path in ipairs(TOOLS) do entries[#entries + 1] = path end
  entries[#entries + 1] = "client/main.lua"
  entries[#entries + 1] = "server/main.lua"
  for _, name in ipairs(assert(seam.list_files(root .. "/server/_trigger"), "缺少地图触发器目录")) do
    if name:match("%.lua$") then entries[#entries + 1] = "server/_trigger/" .. name end
  end
  if tier == "core" then
    entries[#entries + 1] = "client/test/ui/core_live_playtest.lua"
  elseif tier == "matrix" then
    for _, scene in ipairs(scenes or matrix_scenes(root)) do
      entries[#entries + 1] = "client/test/ui/" .. scene .. "_playtest.lua"
    end
  elseif tier == "pointer" then
    entries[#entries + 1] = "tools/playtest_pointer.lua"
    extras["tools/pointer_input.ps1"] = true
  end
  return entries, extras
end

function M.tier_paths(root, tier, scenes)
  local paths = {}
  local entries, extras = tier_entries(root, tier, scenes)
  local dependencies = graph.new_graph(root)
  for _, entry in ipairs(entries) do
    local closure = dependencies.closure(entry)
    assert(not closure.uncertain, closure.reason)
    for path in pairs(closure.paths) do paths[path] = true end
  end
  for path in pairs(extras) do paths[path] = true end
  for _, path in ipairs(M.asset_exports(root)) do paths[path] = true end
  paths[FORMULAS] = nil
  return paths
end

local function inputs(root, opts)
  local paths = M.tier_paths(root, opts.tier, opts.scenes)
  local sorted = {}
  for path in pairs(paths) do sorted[#sorted + 1] = path end
  table.sort(sorted)
  local files = {}
  for index, path in ipairs(sorted) do
    files[index] = { path, sha256.hex(assert(seam.read_file(root .. "/" .. path))) }
  end
  return files
end

local function present(value)
  return type(value) == "string" and value:find("%S") ~= nil
end

function M.content(root, opts, environment)
  assert(present(environment.map_id) and present(environment.editor_cli), "缺少实机环境")
  assert(present(environment.sdk_version), "缺少实机 SDK 版本")
  assert(opts.expect_mode == "dev" or opts.expect_mode == "prod", "缺少构建模式")
  local labels = {}
  for index, viewport in ipairs(opts.viewports or {}) do labels[index] = viewport.label end
  local probe = table.concat({ opts.fast and "tick" or opts.tier, opts.release_check and "goods" or "base",
    opts.screenshot and "shot" or "log", table.concat(opts.scenes or {}, ","), table.concat(labels, ",") }, ":")
  local files = inputs(root, opts)
  local viewport = opts.tier ~= "matrix" and environment.viewport or ""
  local sdk = environment.sdk_version
  local digest = sha256.hex(json.encode({ probe, opts.expect_mode, environment.map_id,
    environment.editor_cli, sdk, viewport, files }))
  return { digest = digest, files = files, probe = probe, tier = opts.tier, mode = opts.expect_mode,
    map_id = environment.map_id, editor_cli = environment.editor_cli, viewports = labels, scenes = opts.scenes,
    viewport = viewport, sdk_version = sdk, release_check = opts.release_check, screenshot = opts.screenshot },
    sha256.hex(digest .. assert(seam.read_file(root .. "/" .. FORMULAS)))
end

local receipt_order = { "schema", "source", "evidence", "report_sha256", "sessions", "result", "content",
  "digest", "files", "probe", "tier", "mode", "map_id", "editor_cli", "viewports", "scenes",
  "viewport", "sdk_version", "release_check", "screenshot" }

local function passed(report)
  assert(report.status == "passed" and report.ok == true and report.passed > 0 and report.failed == 0
    and report.summary.errorCount == 0 and report.summary.warningCount == 0, "实机未通过或无断言")
end

function M.window_incomplete(trace)
  if type(trace) ~= "table" then return true end
  local fresh = type(trace.freshness) == "table" and trace.freshness or nil
  local fresh_status = fresh ~= nil and tostring(fresh.status or "") or ""
  local active_or_done = fresh_status == "FRESH_COMPLETE" or fresh_status == "FRESH_INCOMPLETE"
  return trace.runWindowComplete == false or trace.windowComplete == false
    or (fresh_status ~= "" and not active_or_done) or (fresh ~= nil and fresh.hasRunBegin == false)
end

local function session(report, mode, seen)
  local current = report.play_session
  assert(type(report.previous_session) == "string" and present(current) and not seen[current]
    and current ~= report.previous_session and current == report.final_session, "旧会话或中途切换")
  seen[current] = true
  local trace = report.trace
  assert(trace.playSession == current and trace.windowComplete == true and not M.window_incomplete(trace)
    and trace.freshness.hasRunBegin == true and trace.summary.errorCount == 0
    and trace.summary.warningCount == 0, "原始日志不属于已通过会话")
  local dev = mode == "dev"
  local actual = (report.pointer or report).mode
  assert(actual.server_gm_enabled == dev and actual.client_gm_enabled == dev, "构建模式错配")
  return current
end

local function collect_sessions(content, report)
  if content.tier ~= "matrix" then return { session(report, content.mode, {}) } end
  local sessions, seen = {}, {}
  for _, viewport in ipairs(content.viewports) do
    for _, scene in ipairs(content.scenes) do
      local round = report.rounds[#sessions + 1]
      passed(round)
      assert(round.viewport == viewport and round.scene == scene and round.final_logs_ok == true
        and round.stop_ok == true, "画幅或场景未通过")
      sessions[#sessions + 1] = session(round, content.mode, seen)
    end
  end
  assert(#sessions > 0 and #sessions == #report.rounds, "画幅轮次错配")
  return sessions
end

function M.issue(content, raw)
  local report, pos, err = json.decode(raw)
  assert(not err and not raw:find("%S", pos) and report.schema == "se-snake100.smoke-report/v1", "报告损坏")
  assert(report.content_digest == content.digest and report.tier == content.tier, "内容闭包过期或档位错配")
  assert(report.probe == content.probe and report.map_id == content.map_id and report.editor_cli == content.editor_cli
    and report.sdk_version == content.sdk_version and report.viewport == content.viewport, "实机环境或探针错配")
  assert(content.tier == "matrix" or present(content.viewport), "缺少画幅读回")
  passed(report)
  assert(report.editor_verified == true and report.purpose == "acceptance", "未校验或仅热调")
  if content.release_check then
    assert(report.goods.ok == true and report.goods.total > 0, "商品探针缺失")
  end
  if content.tier == "quick" and content.mode == "prod" then
    assert(report.prod_boundary.ok == true, "缺少生产边界探针")
  end
  if content.screenshot then assert(#report.screenshots > 0, "缺少截图") end
  if content.tier == "pointer" then
    assert(report.pointer.status == "passed" and report.pointer.final_logs_ok == true, "指针探针未通过")
  end
  local sessions = collect_sessions(content, report)
  local receipt = { schema = "se-snake100.device/v1", source = "editor-cli", evidence = "report.json",
    report_sha256 = sha256.hex(raw), sessions = sessions, result = "passed", content = content }
  return json.encode(receipt, { keyorder = receipt_order }), sessions
end

local function verify(root, args, environment, receipt, report, authority)
  assert(present(receipt) and present(report), "缺失实机回执或报告")
  local opts = assert(require("tools.smoke").parse_args(args))
  assert(not (opts.no_restart or opts.allow_warnings or opts.help or opts.clean_evidence), "非正式验收计划")
  local expected, sessions = M.issue(M.content(root, opts, environment), report)
  assert(receipt == expected, "回执与原始证据不符")
  assert(authority and (authority.kind == "run" or authority.kind == "review")
    and present(authority.id) and authority.receipt_sha256 == sha256.hex(receipt), "来源无法核实")
  assert(present(authority.actor) and present(authority.submitter)
    and authority.actor:lower() ~= authority.submitter:lower(), "禁止提交者自报")
  assert(opts.tier ~= "pointer" or authority.kind == "review", "指针验收必须人工签核")
  assert(json.encode(authority.sessions) == json.encode(sessions), "可信记录与试玩会话不符")
  return true
end

function M.verify(...)
  local ok, result = pcall(verify, ...)
  if not ok then return nil, tostring(result) end
  return result
end

return M
