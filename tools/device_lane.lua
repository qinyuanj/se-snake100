local deploy = require("tools.deploy")
local editor = require("tools.editor")
local seam = require("tools.seam")
local receipt = require("tools.device_receipt")
local json = require("dkjson")

local M = {}

local function matched(plan)
  local changes = plan.changes
  return #changes.add + #changes.change + #changes.delete == 0
end

local function plan_for(ctx, opts)
  local plan = assert(deploy.plan(ctx, { dev = opts.expect_mode == "dev" }))
  if not opts.expect_mode then
    if not matched(plan) then plan = assert(deploy.plan(ctx, { dev = true })) end
    opts.expect_mode = plan.dev and "dev" or "prod"
  end
  return plan
end

local function changed_files(root)
  local files = {}
  for _, args in ipairs({ { "diff", "--name-only", "--diff-filter=ACMRT", "-z", "HEAD" },
    { "ls-files", "--others", "--exclude-standard", "-z" } }) do
    local code, text, err = seam.capture_split({ cwd = root, argv = { "git", table.unpack(args) } })
    assert(code == 0, "无法取得改动集：" .. tostring(err))
    for path in text:gmatch("[^%z]+") do files[#files + 1] = path end
  end
  return files
end

local function lint(ctx, plan)
  local files, seen = ctx.changed(ctx.root), {}
  for _, write in ipairs(plan.writes) do files[#files + 1] = write.rel end
  local config, checker = require("luacheck.config"), require("luacheck")
  local stack = config.stack_configs({ (assert(config.load_config(".luacheckrc"))) })
  for _, path in ipairs(files) do
    if path:match("%.lua$") and not seen[path] then
      seen[path] = true
      local src = assert(ctx.fs.read_file(ctx.root .. "/" .. path))
      assert(load(src, "@" .. path, "t", {}))
      if not (path:match("^common/packages/") or path:match("^server/_trigger/")) then
        local issue = checker.check_strings({ src }, { stack:get_options(path) })[1][1]
        if issue then error(path .. ":" .. issue.line .. ": " .. checker.get_message(issue), 0) end
      end
    end
  end
end

local function check_diff(result, map_id, count, writes)
  local data = result.data
  assert(result.exit == 0 and result.ok and data.channel == "online" and data.map_id == map_id, "未连接目标地图")
  local changes, expected = data.changelist, {}
  for _, write in ipairs(writes or {}) do expected[write.rel] = true end
  for _, key in ipairs({ "only-local", "only-on-map", "differs" }) do
    assert(type(changes[key]) == "table", "地图缺少差异清单：" .. key)
    for index, item in pairs(changes[key]) do
      local path = type(item) == "table" and item.path or item
      assert(type(index) == "number" and key ~= "only-on-map" and expected[path], "地图存在未对齐代码：" .. key)
      expected[path] = nil
    end
  end
  assert(not next(expected), "地图差异与部署清单不一致")
  assert(changes.unchanged >= count and count > 0, "地图同步文件数量不足")
  return result
end

local function review(exe, ws)
  local argv = editor.build_argv("push", exe, ws)
  argv[#argv + 1], argv[#argv + 2] = "--dry-run", "--show-diff"
  local result = editor.parse_json_response(seam.capture_split({ argv = argv }))
  assert(result.exit == 0 and result.ok, "推送预演失败")
  print(result.stdout)
  print("请审阅预演。输入 push 确认持久写入地图，其他输入终止：")
  return io.read() == "push"
end

local function apply(ctx, plan, initial)
  assert(initial.in_game_runtime == false and initial.editor_state == "idle", "部署前请先停止试玩")
  local cli, map_id, count = ctx.cli, initial.map_id, plan.changes.unchanged
  local function preflight()
    check_diff(cli.diff(assert(cli.locate()), ctx.ws), map_id, count)
    return { status = "ok" }
  end
  local function finalize(ws, options)
    local pending = plan.writes
    local function diff(exe)
      return check_diff(cli.diff(exe, ws), map_id, count, pending)
    end
    local function push(exe)
      assert(ctx.review(exe, ws), "未批准推送，宿主已写入，请手动复核")
      assert(matched(plan_for(ctx, { expect_mode = plan.dev and "dev" or "prod" })), "预演期间宿主变化")
      diff(exe)
      pending = nil
      return cli.push(exe, ws)
    end
    return editor.run(ws, options, { locate = cli.locate, has_project = cli.has_project,
      validate = cli.validate, diff = diff, push = push })
  end
  ctx.finalize = { preflight = preflight, run = finalize }
  local result = deploy.apply(plan, ctx)
  assert(result.editor_verified == true, table.concat(result.lines, "\n"))
end

function M.verify(ctx, opts, initial)
  assert(initial.is_se_mode == true and initial.map_id and initial.cli_build, "无法确认 SE 地图及工具版本")
  local plan = plan_for(ctx, opts)
  if opts.no_restart then lint(ctx, plan) end
  if opts.apply and not matched(plan) then
    apply(ctx, plan, initial)
    plan = plan_for(ctx, opts)
  end
  assert(matched(plan), "仓库与宿主字节不一致，请先预览 deploy")
  local cli = ctx.cli
  local function diff(exe, workspace)
    return check_diff(cli.diff(exe, workspace), initial.map_id, plan.changes.unchanged)
  end
  local verified = editor.run(ctx.ws, {}, {
    locate = cli.locate, has_project = cli.has_project, validate = cli.validate, diff = diff,
  })
  assert(verified.status == "verified", verified.message or verified.reason)
  local environment = { map_id = initial.map_id, editor_cli = initial.cli_build.version }
  local content, runtime = receipt.content(ctx.root, opts, environment)
  local binding = ctx.root .. "/.toolcache/smoke-session.json"
  if opts.no_restart and initial.in_game_runtime then
    local last = json.decode(seam.read_file(binding) or "")
    assert(last and last.runtime == runtime and last.session == initial.play_session,
      "当前试玩不是已核验的同版会话，请先停止试玩再冷启")
  end

  local function complete(directory, report, raw)
    local _, current = receipt.content(ctx.root, opts, environment)
    assert(current == runtime and matched(plan_for(ctx, opts)), "试玩期间输入或部署已变化")
    diff(assert(cli.locate()), ctx.ws)
    if report.purpose == "acceptance" then
      local bytes = receipt.issue(content, raw)
      assert(seam.write_file(directory .. "/receipt.json", bytes))
    end
    if opts.tier == "quick" then
      assert(seam.write_file(binding, json.encode({ session = report.play_session, runtime = runtime })))
    end
  end
  return { editor_verified = true, content = content, complete = complete }
end

function M.prepare(root, opts, initial)
  local ctx = { root = root, ws = assert(seam.resolve_workspace()), fs = deploy.default_fs(), cli = editor,
    changed = changed_files, review = review }
  return M.verify(ctx, opts, initial)
end

return M
