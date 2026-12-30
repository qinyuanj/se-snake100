local seam = require("tools.seam")
local exit_code = seam.exit_code
local ci_scope = require("tools.ci_scope")

local M = {
  LANES = {
    { name = "fast", summary = "离线单测与原生测试（不含 tests/integration 与 slow，不跳过工具子进程测试）" },
    { name = "full", summary = "完整车道：native + unit（含 tests/integration 与 slow）" },
    { name = "native", summary = "原生门禁车道：tests/native 与 tests/native/slow" },
    { name = "unit", summary = "玩法与集成车道：tests/unit/snake 与 tests/integration，支持按作用域分片" },
    { name = "integration", summary = "跨模块宿主与整房集成车道：仅 tests/integration" },
  },
  DEFAULT_LANE = "fast", DEFAULT_JOBS = 1, DEFAULT_SHARD_TIMEOUT = 120, MAX_JOBS = 12,
  -- 共用固定临时路径的目录在 busted 多分片下必须单独串行执行。
  SERIAL_ROOTS = { ["tests/native/slow"] = "固定路径 tmp/sync-transport-test 与 deploy-transport-test" },
  -- 历史慢测试耗时基线（毫秒），仅用于分片 LPT 分桶均衡，绝不跳过测试。
  WEIGHTS = {
    ["tests/native/ci_gate_contract_test.lua"] = 4704,
    ["tests/native/ci_scope_test.lua"] = 47096,
    ["tests/native/cli_test.lua"] = 9964,
    ["tests/native/lint_test.lua"] = 4924,
    ["tests/native/repo_contracts_test.lua"] = 4516,
    ["tests/native/runner_assert_contract_test.lua"] = 2816,
    ["tests/native/seam_test.lua"] = 8746,
    ["tests/native/shard_runner_test.lua"] = 18600,
    ["tests/native/slow/deploy_transport_test.lua"] = 14184,
    ["tests/native/slow/sync_transport_test.lua"] = 10131,
    ["tests/native/ui_contract_guard_test.lua"] = 815,
    ["tests/integration/host_adapter_test.lua"] = 1057,
    ["tests/integration/host_persistence_queue_test.lua"] = 20870,
    ["tests/integration/host_purchase_receipt_test.lua"] = 19470,
    ["tests/integration/host_purchase_timeout_test.lua"] = 5904,
    ["tests/integration/movement_test.lua"] = 830,
    ["tests/integration/npc_test.lua"] = 5802,
    ["tests/integration/performance_test.lua"] = 9847,
    ["tests/integration/purchase_interleaving_test.lua"] = 22007,
    ["tests/integration/r5_phase_boundary_test.lua"] = 6110,
    ["tests/integration/r7_phase_boundary_test.lua"] = 10127,
    ["tests/integration/real_engine_adapter_test.lua"] = 17002,
    ["tests/unit/snake/absorption_test.lua"] = 2080,
    ["tests/unit/snake/auto_turret_test.lua"] = 1655,
    ["tests/unit/snake/collision_test.lua"] = 4080,
    ["tests/unit/snake/disguise_mine_test.lua"] = 955,
    ["tests/unit/snake/drop_pool_test.lua"] = 3835,
    ["tests/unit/snake/gm_panel_test.lua"] = 425,
    ["tests/unit/snake/host_session_test.lua"] = 1245,
    ["tests/unit/snake/mud_swamp_test.lua"] = 2721,
    ["tests/unit/snake/natural_spawn_test.lua"] = 1801,
    ["tests/unit/snake/npc_ai_test.lua"] = 8975,
    ["tests/unit/snake/purchase_test.lua"] = 669,
    ["tests/unit/snake/r6_phase_boundary_test.lua"] = 1667,
    ["tests/unit/snake/revive_panel_test.lua"] = 1509,
    ["tests/unit/snake/revive_shop_test.lua"] = 4927,
    ["tests/unit/snake/revive_test.lua"] = 2289,
    ["tests/unit/snake/scalpel_test.lua"] = 624,
    ["tests/unit/snake/server_core_test.lua"] = 1896,
    ["tests/unit/snake/skills_test.lua"] = 2119,
  },
}

local VALID_SCOPES, LANE_SET = {}, {}
for _, sc in ipairs(ci_scope.SCOPES) do VALID_SCOPES[sc] = true end
for _, l in ipairs(M.LANES) do LANE_SET[l.name] = true end

local function current_lua_exe()
  for i = -1, type(arg) == "table" and -8 or 0, -1 do
    local e = arg[i]
    if type(e) == "string" and e ~= "" and not e:match("^%-") and seam.exists(e) then return e end
  end
  local f = seam.find_on_path(package.config:sub(1, 1) == "/" and { "lua5.4", "lua" } or { "lua.exe", "lua54.exe" })
  return (f and f[1]) or "lua"
end

function M.usage()
  local lanes = {}
  for i, l in ipairs(M.LANES) do lanes[i] = string.format("  %-11s %s", l.name, l.summary) end
  return "用法: lua tools/cli.lua test [fast|full|native|unit|integration] [--jobs N] [--shard k/N] [--scope "
    .. ci_scope.scope_list_pattern() .. "] [--engine auto|fast|busted] [--no-cache|--fresh]"
    .. " [--shard-timeout SEC] [--compact] [-- <参数>...]\n" .. table.concat(lanes, "\n") .. "\n"
end

local ENGINES = { auto = true, fast = true, busted = true }
local OPT_SPECS = {
  ["--help"] = "help", ["-h"] = "help", ["--compact"] = "compact",
  ["--no-cache"] = "no_cache", ["--fresh"] = "no_cache",
  ["--engine"] = { f = "engine", miss = "--engine 缺值" },
  ["--jobs"] = { f = "jobs", miss = "--jobs 缺值" },
  ["--shard-timeout"] = { f = "shard_timeout", miss = "--shard-timeout 缺值" },
  ["--shard"] = { f = "shard", nd = true, dup = "重复 --shard", miss = "--shard 缺 k/N" },
  ["--scope"] = { f = "scope", nd = true, dup = "重复 --scope", miss = "--scope 缺作用域" },
}

local function check_int(raw, lo, hi)
  local n = tonumber(raw)
  return (n and n == math.floor(n) and n >= lo and (not hi or n <= hi)) and math.floor(n) or nil
end

local function parse(args)
  local opts, seen, i = { rest = {}, shard_timeout = M.DEFAULT_SHARD_TIMEOUT, engine = "auto", scope = "full" }, {}, 1
  while i <= #args do
    local a = args[i]
    if a == "--" then
      for j = i + 1, #args do opts.rest[#opts.rest + 1] = args[j] end
      break
    end
    local flag, eq = a:match("^(%-%-[%w%-]+)=(.*)$")
    local sp = OPT_SPECS[flag or a]
    if type(sp) == "string" and not eq then opts[sp] = true
    elseif type(sp) == "table" then
      if sp.dup and seen[sp.f] then return nil, sp.dup end
      seen[sp.f] = true
      local val = eq or args[i + 1]
      if not eq and (not val or (sp.nd and val:sub(1, 1) == "-")) then return nil, sp.miss end
      opts[sp.f], i = val, i + (eq and 0 or 1)
    elseif a:sub(1, 1) == "-" then return nil, "未知参数: " .. a
    elseif opts.lane or not LANE_SET[a] then return nil, "无效车道: " .. a
    else opts.lane = a end
    i = i + 1
  end
  opts.lane = opts.lane or M.DEFAULT_LANE
  if not VALID_SCOPES[opts.scope] then return nil, "未知 --scope: " .. tostring(opts.scope) end
  if not ENGINES[opts.engine] then return nil, "未知 --engine: " .. tostring(opts.engine) end
  local j = opts.jobs ~= nil and check_int(opts.jobs, 1, M.MAX_JOBS) or nil
  if opts.jobs ~= nil and not j then return nil, "--jobs 需 1.." .. M.MAX_JOBS end
  opts.jobs, opts.shard_timeout = j, check_int(opts.shard_timeout, 1)
  if not opts.shard_timeout then return nil, "--shard-timeout 需正整数" end
  if opts.shard ~= nil then
    local ks, ns = tostring(opts.shard):match("^(%d+)/(%d+)$")
    if not ks then return nil, "--shard 格式错误: " .. tostring(opts.shard) end
    local k, n = tonumber(ks), tonumber(ns)
    if #ks > 12 or #ns > 12 or k < 1 or k > n or n > 10000 then return nil, "--shard 越界" end
    opts.shard = { k = k, n = n }
  end
  return opts
end

local function collect_roots(root, dirs, rec, pat, dedup_sort)
  local files, seen = {}, {}
  for _, dir in ipairs(dirs) do
    local abs = seam.is_absolute(dir) and dir or (root .. "/" .. dir)
    if seam.is_dir(abs) then
      local names = rec and (seam.list_files(abs) or {}) or {}
      if not rec then
        for _, e in ipairs(seam.list_entries(abs)) do
          if not e.dir then names[#names + 1] = e.name end
        end
      end
      table.sort(names)
      for _, nm in ipairs(names) do
        local f = dir .. "/" .. nm
        if nm:match("[^/]*$"):find(pat) and nm:match("%.lua$") and not seen[f] then
          seen[f], files[#files + 1] = true, f
        end
      end
    elseif seam.exists(abs) then
      if not seen[dir] then seen[dir], files[#files + 1] = true, dir end
    else return nil, "找不到目录: " .. dir end
  end
  if dedup_sort then table.sort(files) end
  return files
end

local REST_VALUE_OPTS = {
  ["--filter"] = true, ["--filter-out"] = true, ["--output"] = true, ["--helper"] = true,
  ["--lua"] = true, ["--lpath"] = true, ["--cpath"] = true, ["--pattern"] = true,
  ["--tag"] = true, ["--tags"] = true, ["--exclude-tag"] = true, ["--exclude-tags"] = true,
  ["--seed"] = true, ["--name"] = true, ["-o"] = true, ["-t"] = true, ["-k"] = true,
}

local function scan_rest(root, rest)
  local fast_ok, has_filter, exp_arg, has_file, exp_dir, i = true, false, nil, false, nil, 1
  while i <= #rest do
    local a = rest[i]
    if REST_VALUE_OPTS[a] then
      has_filter = has_filter or a == "--filter"
      if (a ~= "--filter" and a ~= "--filter-out") or not rest[i + 1] then fast_ok = false end
      i = i + 1
    elseif a:sub(1, 1) == "-" then
      local is_f = a:sub(1, 9) == "--filter="
      has_filter = has_filter or is_f
      fast_ok = fast_ok and (is_f or a:sub(1, 13) == "--filter-out=" or a == "--profile" or a == "--compact")
    else
      exp_arg = exp_arg or a
      if not exp_dir and (seam.is_dir(root .. "/" .. a) or seam.is_dir(a)) then exp_dir = a end
      local ex = seam.exists(root .. "/" .. a) or seam.exists(a)
      has_file, fast_ok = has_file or ex, fast_ok and ex
    end
    i = i + 1
  end
  return fast_ok, has_filter, exp_arg, has_file, exp_dir
end

local function build_buckets(root, files, count, dedup)
  local base, seen, items = type(M.WEIGHTS) == "table" and M.WEIGHTS or nil, {}, {}
  for _, file in ipairs(files) do
    if not dedup or not seen[file] then
      seen[file] = true
      local weight = base and base[file]
      if type(weight) ~= "number" or weight <= 0 then weight = (seam.size(root .. "/" .. file) or 0) / 100 end
      items[#items + 1] = { file = file, weight = weight }
    end
  end
  table.sort(items, function(a, b)
    if a.weight ~= b.weight then return a.weight > b.weight end
    return a.file < b.file
  end)
  local buckets = {}
  for i = 1, count do buckets[i] = { weight = 0, files = {} } end
  for _, it in ipairs(items) do
    local best = buckets[1]
    for i = 2, #buckets do
      if buckets[i].weight < best.weight then best = buckets[i] end
    end
    best.weight, best.files[#best.files + 1] = best.weight + it.weight, it.file
  end
  for _, b in ipairs(buckets) do table.sort(b.files) end
  return buckets
end

function M.shard_files(root, files, jobs)
  return build_buckets(root, files, math.min(jobs, #files), false)
end
function M.plan_global_shards(root, files, n) return build_buckets(root, files, n, true) end

local SUMMARY = "(%d+) successe?s? / (%d+) failures? / (%d+) errors? / (%d+) pending : ([%d%.]+) second"
local ZERO_CASES_NOTE = "test: 这次一条用例都没有跑到（--filter 是否写错？），0 成功不等于通过\n"

local function parse_pass(code, text)
  local found
  for s, f, e, p in (text or ""):gmatch(SUMMARY) do
    found = { successes = tonumber(s), failures = tonumber(f), errors = tonumber(e), pending = tonumber(p) }
  end
  return found, code == 0 and found ~= nil and found.failures == 0 and found.errors == 0
end

local function print_block(hdr, out)
  if hdr ~= "" then io.stdout:write(hdr .. "\n") end
  if out and out ~= "" then io.stdout:write(out .. (out:sub(-1) == "\n" and "" or "\n")) end
end

local function append_argv(...)
  local argv = {}
  for i = 1, select("#", ...) do
    for _, v in ipairs(select(i, ...) or {}) do argv[#argv + 1] = v end
  end
  return argv
end

local function account_shard(t, code, out)
  local sum = code ~= nil and (parse_pass(code, out)) or nil
  if sum then
    t.successes, t.failures = t.successes + sum.successes, t.failures + sum.failures
    t.errors, t.pending = t.errors + sum.errors, t.pending + sum.pending
  else t.crashed, t.errors = t.crashed + 1, t.errors + 1 end
  return code ~= 0
end

-- 批量派生分片子进程并以 wait_any_bg 非忙等轮询；超时终止进程树并保留日志目录。
local function run_shards(ctx, plans)
  local handles, total, finished, failed = seam.spawn_bg_batch(plans), #plans, 0, false
  local started, timeout, compact = seam.wall_time(), ctx.opts.shard_timeout, ctx.opts.compact
  while finished < total do
    local pending, hs = {}, {}
    for i = 1, total do
      local h = handles[i]
      if h then
        local code = seam.bg_done(h)
        if code ~= nil then
          handles[i], finished = nil, finished + 1
          local out, hdr = seam.bg_output(h), string.format("--- 分片 %d/%d 退出码 %d ---", i, total, code)
          if code ~= 0 then hdr = hdr .. "\n--- 日志目录 " .. h.dir .. " ---"
          else seam.bg_close(h) end
          local _, clean = parse_pass(code, out)
          if not compact or not clean then print_block(hdr, out) end
          failed = account_shard(ctx.totals, code, out) or failed
        else pending[#pending + 1], hs[#hs + 1] = i, h end
      end
    end
    if finished >= total then break end
    local elapsed = seam.wall_time() - started
    if elapsed > timeout then
      for _, h in ipairs(hs) do seam.kill_bg(h) end
      seam.sleep(50)
      for _, idx in ipairs(pending) do
        local h, out = handles[idx], seam.bg_output(handles[idx])
        print_block(string.format("分片 %d/%d 超过 %d 秒没有完成，按崩溃计\n日志目录 %s", idx, total, timeout, h.dir), out)
        failed = account_shard(ctx.totals, nil, out) or failed
      end
      break
    end
    seam.wait_any_bg(hs, math.min(200, math.max(1, math.floor((timeout - elapsed) * 1000))))
  end
  return failed
end

local function finish_run(ctx, failed)
  local t = ctx.totals
  if t.crashed > 0 then io.stdout:write(string.format("test: %d 个分片超时或崩溃\n", t.crashed)) end
  if not failed and t.successes == 0 then
    failed = true
    io.stdout:write(ZERO_CASES_NOTE)
  end
  io.stdout:write(string.format(
    "%d successes / %d failures / %d errors / %d pending : %.2f seconds\n",
    t.successes, t.failures, t.errors, t.pending, seam.wall_time() - ctx.started
  ))
  return (failed or t.failures + t.errors > 0) and exit_code.FAILURE or exit_code.OK
end

local function capture_one(ctx, argv, env)
  local code, out = seam.capture({ argv = argv, cwd = ctx.root, tmp_dir = ctx.root .. "/tmp", env = env })
  local _, clean = parse_pass(code, out)
  if not ctx.opts.compact or not clean then print_block("", out) end
  return account_shard(ctx.totals, code, out)
end

local function run_bucketed(ctx, files, spec)
  if #files == 0 then return false end
  local jobs = math.min(spec.jobs, #files)
  if jobs == 1 then return capture_one(ctx, append_argv(spec.base, spec.rest, files), ctx.child_env()) end
  local plans = {}
  for index, bucket in ipairs(M.shard_files(ctx.root, files, jobs)) do
    plans[index] = { argv = append_argv(spec.base, spec.rest, bucket.files), cwd = ctx.root,
      tmp_dir = ctx.root .. "/tmp", env = ctx.child_env(tostring(index)) }
  end
  return run_shards(ctx, plans)
end

function M.main(args, env)
  local function fail(code, msg)
    io.stderr:write("test: " .. msg .. "\n")
    return code
  end
  local opts, err = parse(args or {})
  if not opts then return fail(2, err .. "\n\n" .. M.usage():sub(1, -2)) end
  if opts.help then
    io.stdout:write(M.usage())
    return 0
  end
  local root = (env and env.repo_root and seam.is_absolute(env.repo_root))
    and env.repo_root or assert(seam.absolute("."))
  local fast_ok, has_filter, exp_arg, has_file, exp_dir = scan_rest(root, opts.rest)
  if (opts.shard or opts.scope ~= "full") and exp_arg then
    return fail(exit_code.USAGE, (opts.shard and "--shard" or "--scope") .. " 不能与 -- 后路径混用: " .. exp_arg)
  end
  local ok_cfg, cfg = pcall(dofile, root .. "/.busted")
  if not ok_cfg or type(cfg) ~= "table" then return fail(exit_code.FAILURE, "读取 .busted 失败: " .. tostring(cfg)) end
  local task, all = cfg[opts.lane] or cfg.default, cfg._all or {}
  if type(task) ~= "table" or type(task.ROOT) ~= "table" or #task.ROOT == 0 then
    return fail(exit_code.FAILURE, ".busted 车道 " .. opts.lane .. " 没有 ROOT")
  end
  local stale = {}
  for d in pairs(M.SERIAL_ROOTS) do stale[d] = true end
  for _, t in pairs(cfg) do
    if type(t) == "table" and type(t.ROOT) == "table" then
      for _, d in ipairs(t.ROOT) do stale[d] = nil end
    end
  end
  if next(stale) then return fail(exit_code.FAILURE, "SERIAL_ROOTS 含无效 ROOT: " .. next(stale)) end

  local tok = string.format("%d-%d", os.time(), math.floor(os.clock() * 1000 + 0.5))
  local function child_env(s) return { SE_TEST_PROCESS = s and (tok .. "-" .. s) or tok } end
  local rec = task.recursive == true or (task.recursive == nil and all.recursive == true)
  local function discover(dirs, def_pat, dedup)
    return collect_roots(root, dirs, rec, task.pattern or all.pattern or def_pat, dedup)
  end

  local only_files = nil
  if opts.shard or opts.scope ~= "full" then
    local files, ferr = discover(task.ROOT, "_test", true)
    if not files then return fail(exit_code.FAILURE, tostring(ferr)) end
    if opts.scope ~= "full" then
      files, ferr = ci_scope.filter_files(files, opts.scope, { root = root })
      if not files or #files == 0 then
        return fail(exit_code.FAILURE, "--scope " .. opts.scope .. " 失败: " .. tostring(ferr or "命中 0 文件"))
      end
    end
    only_files = opts.shard and M.plan_global_shards(root, files, opts.shard.n)[opts.shard.k].files or files
    if #only_files == 0 then
      io.stdout:write("0 successes / 0 failures / 0 errors / 0 pending : 0.00 seconds\n")
      return exit_code.OK
    end
  end

  local ctx = { root = root, opts = opts, started = seam.wall_time(), child_env = child_env,
    totals = { successes = 0, failures = 0, errors = 0, pending = 0, crashed = 0 } }

  -- auto 模式下仅当 -- 后参数全部受 fast_runner 支持才走轻量执行器，否则回退 busted。
  if opts.engine == "fast" or (opts.engine == "auto" and fast_ok) then
    local runner = root .. "/tools/fast_runner.lua"
    if not seam.exists(runner) then return fail(exit_code.FAILURE, "找不到轻量执行器 " .. runner) end
    local base = { current_lua_exe(), runner, "--run=" .. opts.lane, opts.compact and "--compact" or nil }
    if has_file then return finish_run(ctx, capture_one(ctx, append_argv(base, opts.rest), child_env())) end
    local cpus = math.floor(tonumber(os.getenv("NUMBER_OF_PROCESSORS")) or 0)
    local jobs = opts.jobs or (has_filter and 1 or (cpus < 1 and 4 or (cpus >= 12 and 8 or math.min(cpus, M.MAX_JOBS))))
    local to_run = only_files
    if not to_run then to_run, err = discover(task.ROOT, "_test", false) end
    if not to_run then return fail(exit_code.FAILURE, err) end
    -- 待跑集含墙钟/CPU 采样敏感元测试 shard_runner_test 时限流并发 <= 2 消除 Windows 超订假红；
    -- 待跑集全为 tests/native/ 时多含嵌套子进程，默认并发封顶 4 以减轻进程创建争抢。
    local all_native, has_timing_sensitive = #to_run > 0, false
    for _, file in ipairs(to_run) do
      if file == "tests/native/shard_runner_test.lua" then has_timing_sensitive = true end
      if not file:match("^tests/native/") then all_native = false end
    end
    if not opts.jobs and has_timing_sensitive and jobs > 2 then jobs = 2
    elseif not opts.jobs and all_native and jobs > 4 then jobs = 4 end
    return finish_run(ctx, run_bucketed(ctx, to_run, { jobs = jobs, base = base, rest = opts.rest }))
  end

  local busted = seam.which("busted")
  if not busted then return fail(exit_code.UNAVAILABLE, "找不到 busted，请确认在 PATH 中") end
  local jobs, base_argv = opts.jobs or M.DEFAULT_JOBS, append_argv({ busted, "--run=" .. opts.lane }, opts.rest)
  if only_files then return finish_run(ctx, run_bucketed(ctx, only_files, { jobs = jobs, base = base_argv })) end
  if jobs <= 1 then return finish_run(ctx, capture_one(ctx, base_argv, child_env())) end
  if exp_dir then return fail(2, "-- 后目录 " .. exp_dir .. " 与 --jobs 分片冲突") end
  local segs, failed = {}, false
  for _, dir in ipairs(task.ROOT) do
    local blk, last = M.SERIAL_ROOTS[dir], segs[#segs]
    if last and last.blk == blk then last.roots[#last.roots + 1] = dir
    else segs[#segs + 1] = { blk = blk, roots = { dir } } end
  end
  for _, seg in ipairs(segs) do
    if seg.blk then failed = capture_one(ctx, append_argv(base_argv, seg.roots), child_env()) or failed
    else
      local files, ferr = discover(seg.roots, "_spec", false)
      if not files or #files == 0 then return fail(exit_code.FAILURE, ferr or "并行段无测试文件") end
      failed = run_bucketed(ctx, files, { jobs = jobs, base = base_argv }) or failed
    end
  end
  return finish_run(ctx, failed)
end

return M
