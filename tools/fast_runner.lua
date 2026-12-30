package.path = "./?.lua;./?/init.lua;" .. package.path
local lfs = require("lfs")

local function norm_path(p) return type(p) == "string" and p:gsub("\\", "/"):gsub("^%./", "") or nil end

-- 与 busted 2.3.0 core.lua 对齐：luassert 断言失败抛带 __type = "failure" 的对象而非普通错误。
local failure_mt = { __index = {}, __tostring = function(e) return tostring(e.message) end, __type = "failure" }
local failure_mt_no_string = { __index = {}, __type = "failure" }

local function fail(msg, level)
  local raw_level = (type(level) ~= "number" or level <= 0) and level or nil
  local _, emsg = pcall(error, msg, raw_level or (level or 1) + 2)
  local has_str = type(msg) == "string" or (debug.getmetatable(msg) or {}).__tostring
  error(setmetatable({ message = emsg }, has_str and failure_mt or failure_mt_no_string), raw_level or (level or 1) + 1)
end

-- 仅改写 luassert 入口函数的独立 _ENV 副本，避免污染全局 _G.error。
local function bind_error(callable, value)
  local f, up, name, base_env = (debug.getmetatable(callable) or {}).__call or callable, 0
  repeat
    up = up + 1
    name, base_env = debug.getupvalue(f, up)
  until name == "_ENV" or name == nil
  if name then
    debug.upvaluejoin(f, up, function() return name end, 1)
    debug.setupvalue(f, up, setmetatable({ error = value }, { __index = base_env or _G }))
  end
end

local luassert = require("luassert")
bind_error(luassert, fail)
bind_error(luassert.is_true, fail)

local function errortype(obj)
  local mt = type(obj) == "table" and debug.getmetatable(obj) or nil
  return (mt == failure_mt or mt == failure_mt_no_string) and "failure" or "error"
end

local VAL_OPTS = { run = "lane", filter = "filters", ["filter-out"] = "filter_outs" }

local function parse_args(argv)
  local opts = { lane = "fast", filters = {}, filter_outs = {}, targets = {}, compact = false, profile = false }
  local i = 1
  while i <= #argv do
    local a = argv[i]
    if a == "--compact" or a == "--profile" then
      opts[a:sub(3)] = true
    elseif a:sub(1, 1) == "-" then
      local k, v = a:match("^%-%-([%w%-]+)=(.*)$")
      local field = VAL_OPTS[k or (a:sub(1, 2) == "--" and a:sub(3) or "")]
      if not field then
        io.stderr:write("fast_runner: 未知选项 " .. a .. "\n")
        os.exit(2)
      end
      local val = k and v or argv[i + 1]
      if type(opts[field]) == "table" then opts[field][#opts[field] + 1] = val
      else opts[field] = val end
      if not k then i = i + 1 end
    else opts.targets[#opts.targets + 1] = a end
    i = i + 1
  end
  return opts
end

local function collect_dir_files(dir, pattern, recursive, out)
  local mode = lfs.attributes(dir, "mode")
  if mode == "file" then
    out[#out + 1] = dir
    return
  end
  if mode ~= "directory" then error("找不到测试路径: " .. tostring(dir), 0) end
  local names, subdirs = {}, {}
  for entry in lfs.dir(dir) do
    if entry ~= "." and entry ~= ".." then
      local full = dir .. "/" .. entry
      local emode = lfs.attributes(full, "mode")
      if emode == "file" and entry:find(pattern) and entry:match("%.lua$") then names[#names + 1] = full
      elseif emode == "directory" and recursive then subdirs[#subdirs + 1] = full end
    end
  end
  table.sort(names)
  for _, p in ipairs(names) do out[#out + 1] = p end
  table.sort(subdirs)
  for _, sd in ipairs(subdirs) do collect_dir_files(sd, pattern, true, out) end
end

local function any_match(name, list)
  for i = 1, #list do
    if name:find(list[i]) then return true end
  end
  return false
end

local opts, cfg = parse_args(arg or {}), dofile(".busted")
local all, task = cfg._all or {}, cfg[opts.lane] or cfg.default or {}
local pattern = task.pattern or all.pattern or "_test"
local recursive = task.recursive == true or (task.recursive == nil and all.recursive == true)
if task.helper or all.helper then assert(loadfile(task.helper or all.helper))() end
_G.assert = luassert

local files = {}
for _, r in ipairs(#opts.targets > 0 and opts.targets or (task.ROOT or {})) do
  collect_dir_files(r, pattern, recursive, files)
end

local t_start, cnt = os.clock(), { ok = 0, fail = 0, err = 0, pend = 0 }
local fail_reports, file_reports, current_suite = {}, {}, nil

local function new_suite(name, parent)
  return {
    kind = "describe", name = name, parent = parent, children = {},
    before_each = {}, after_each = {}, setup = {}, teardown = {},
  }
end

local function define_describe(name, fn)
  local s, prev = new_suite(name, current_suite), current_suite
  current_suite.children[#current_suite.children + 1], current_suite = s, s
  fn()
  current_suite = prev
end

_G.describe, _G.context = define_describe, define_describe
_G.it = function(name, fn)
  current_suite.children[#current_suite.children + 1] = { kind = "it", name = name, fn = fn, parent = current_suite }
end
_G.pending = function(name)
  current_suite.children[#current_suite.children + 1] = { kind = "pending", name = name, parent = current_suite }
end
for _, hook in ipairs({ "before_each", "after_each", "setup", "teardown" }) do
  _G[hook] = function(fn) current_suite[hook][#current_suite[hook] + 1] = fn end
end

local function collect_hooks(suite, field, out)
  if suite.parent then collect_hooks(suite.parent, field, out) end
  for i = 1, #suite[field] do out[#out + 1] = suite[field][i] end
end

local function run_protected(fn)
  local trace
  local ok, err = xpcall(fn, function(e)
    trace = debug.traceback("", 2)
    return e
  end)
  return ok, err, trace
end

local function add_report(tag, file_path, title, err, trace)
  fail_reports[#fail_reports + 1] = string.format(
    "%s -> %s\n%s\n%s\n%s", tag, file_path, title, tostring(err), trace or ""
  )
end

-- 钩子失败统一计入 errors 并保留独立堆栈；after_each 与 teardown 按逆序清理。
local function run_hooks(list, reverse, file_path, label, kind)
  local all_ok = true
  local start_i, stop_i, step = reverse and #list or 1, reverse and 1 or #list, reverse and -1 or 1
  for i = start_i, stop_i, step do
    local ok, err, trace = run_protected(list[i])
    if not ok then
      all_ok, cnt.err = false, cnt.err + 1
      add_report("Error", file_path, label .. " (" .. kind .. ")", err, trace)
    end
  end
  return all_ok
end

local function join_name(a, b) return a == "" and b or (a .. " " .. b) end

local function run_case(suite, child, full_name, file_path)
  if (#opts.filters > 0 and not any_match(full_name, opts.filters)) or any_match(full_name, opts.filter_outs) then
    return
  end
  local befores, afters = {}, {}
  collect_hooks(suite, "before_each", befores)
  collect_hooks(suite, "after_each", afters)
  if run_hooks(befores, false, file_path, full_name, "before_each") then
    local ok, err, trace = run_protected(child.fn)
    if ok then
      cnt.ok = cnt.ok + 1
    else
      local is_fail = errortype(err) == "failure"
      local key = is_fail and "fail" or "err"
      cnt[key] = cnt[key] + 1
      add_report(is_fail and "Failure" or "Error", file_path, full_name, err, trace)
    end
  end
  run_hooks(afters, true, file_path, full_name, "after_each")
end

local function run_suite(suite, prefix, file_path)
  local full_prefix = join_name(prefix, suite.name)
  if run_hooks(suite.setup, false, file_path, full_prefix, "setup") then
    for i = 1, #suite.children do
      local child = suite.children[i]
      if child.kind == "describe" then run_suite(child, full_prefix, file_path)
      elseif child.kind == "pending" then cnt.pend = cnt.pend + 1
      else run_case(suite, child, join_name(full_prefix, child.name), file_path) end
    end
  end
  run_hooks(suite.teardown, true, file_path, full_prefix, "teardown")
end

for _, f in ipairs(files) do
  local norm_f, ft0 = norm_path(f), os.clock()
  current_suite = new_suite("", nil)
  local chunk, err = loadfile(f)
  local ok = chunk ~= nil
  if ok then ok, err = xpcall(chunk, debug.traceback) end
  if not ok then
    cnt.err = cnt.err + 1
    fail_reports[#fail_reports + 1] = string.format("Error -> %s\n%s", f, tostring(err))
  else run_suite(current_suite, "", f) end
  if opts.profile then
    file_reports[#file_reports + 1] = { file = norm_f, ms = (os.clock() - ft0) * 1000.0 }
  end
end

for _, rep in ipairs(fail_reports) do io.stdout:write("\n" .. rep .. "\n") end
io.stdout:write(string.format(
  "%d successes / %d failures / %d errors / %d pending : %.3f seconds\n",
  cnt.ok, cnt.fail, cnt.err, cnt.pend, os.clock() - t_start
))
if opts.profile then
  table.sort(file_reports, function(a, b) return a.ms > b.ms end)
  for k = 1, math.min(20, #file_reports) do
    io.stdout:write(string.format("%2d. %7.1fms  %s\n", k, file_reports[k].ms, file_reports[k].file))
  end
end
os.exit((cnt.fail + cnt.err) == 0 and 0 or 1)
