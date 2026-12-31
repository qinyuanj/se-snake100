-- 宿主持久化与事务编排：账号档案、购买幂等与全服历史榜自定义存档状态机，零引擎全局。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")

local LIMITS = Protocol.LIMITS
local MAX_SCORE, MAX_AID, AID_PAT = LIMITS.MAX_SCORE, LIMITS.MAX_ACCOUNT_ID_BYTES, "^[A-Za-z0-9_%.:@%-]+$"
local DEFAULT_MAX_RETRIES, DEFAULT_MAX_ERRORS, SCHEMA_VERSION = 3, 100, 2
local DEFAULT_ARCHIVE_FAILURES, DEFAULT_ARCHIVE_BACKOFF_S = 3, 1.0
local ARCHIVE_NOT_CONFIGURED_PREFIX = "archive_not_configured:"
local STATUS = { UNLOADED = "unloaded", LOADING = "loading", LOADED = "loaded", LOAD_FAILED = "load_failed" }
local KILLS_BOARD, REVIVES_BOARD = Protocol.LEADERBOARD_BOARDS.KILLS, Protocol.LEADERBOARD_BOARDS.REVIVES
local LEADERBOARD_BOARDS = { KILLS_BOARD, REVIVES_BOARD }
local BOARD_FIELDS = { [KILLS_BOARD] = "lifetime_kill_count", [REVIVES_BOARD] = "lifetime_revive_count" }
local BOARD_ARCHIVES = {
  [KILLS_BOARD] = { name = Kernel.Config.GLOBAL_ARCHIVE_NAMES.KILL, field = BOARD_FIELDS[KILLS_BOARD] },
  [REVIVES_BOARD] = { name = Kernel.Config.GLOBAL_ARCHIVE_NAMES.REVIVE, field = BOARD_FIELDS[REVIVES_BOARD] },
}
local COUNT_FIELDS = { "gold_beans", "paradise_coins", "lifetime_kill_count", "lifetime_revive_count" }
local RECORD_TABLES = {
  "processed_requests", "processed_request_order", "processed_leaderboard_deltas", "processed_leaderboard_delta_order",
}

local UPGRADE_LIMITS = {}
for key, spec in pairs(Kernel.Config.PERMANENT_UPGRADES) do
  UPGRADE_LIMITS[#UPGRADE_LIMITS + 1] = { key = key, max = spec.MAX_LEVELS }
end
table.sort(UPGRADE_LIMITS, function(a, b) return a.key < b.key end)

---@class SnakeAccountRecord
---@field schema_version integer
---@field revision integer
---@field gold_beans integer
---@field paradise_coins integer
---@field lifetime_kill_count integer
---@field lifetime_revive_count integer
---@field permanent_levels table<string, integer>
---@field processed_requests table<string, table>
---@field processed_request_order string[]
---@field processed_leaderboard_deltas table<string, table>
---@field processed_leaderboard_delta_order string[]

---@class SnakeAccountLoad
---@field account_id string
---@field previous_status string
---@field order integer
---@field is_current fun(): boolean

---@class SnakePendingLeaderboardDelta
---@field board string
---@field account_id string
---@field delta integer
---@field delta_id string
---@field state SnakeArchiveState
---@field seq integer
---@field archive_committed boolean
---@field local_committed boolean
---@field done? boolean

---@class SnakeArchiveWork
---@field force boolean?
---@field load_all boolean?
---@field run fun(): boolean, string?
---@field on_spawn_failed? fun(err: any)

---@class SnakeArchiveItem
---@field configured boolean
---@field id? integer
---@field loaded boolean
---@field base integer
---@field delta integer
---@field dirty boolean
---@field load_failures integer
---@field next_load_at number
---@field write_failures integer
---@field next_write_at number

---@class SnakeArchiveState
---@field account_id string
---@field player table
---@field is_current? fun(): boolean
---@field active boolean
---@field epoch integer
---@field next_seq integer
---@field items table<string, SnakeArchiveItem>
---@field processed table<string, SnakePendingLeaderboardDelta>
---@field processed_order string[]
---@field pending_by_board table<string, SnakePendingLeaderboardDelta[]>

local function deep_copy(v)
  if type(v) ~= "table" then return v end
  local copy = {}
  for k, item in pairs(v) do copy[k] = deep_copy(item) end
  return copy
end

local function copy_tables(dst, src, fields, prefix)
  for _, f in ipairs(fields) do
    local v = src[f]
    if v ~= nil then
      if type(v) ~= "table" then return false, prefix .. f end
      dst[f] = deep_copy(v)
    end
  end
  return true, nil
end

local function valid_aid(id) return type(id) == "string" and #id > 0 and #id <= MAX_AID and id:match(AID_PAT) ~= nil end

local function exact_int(v, a, b) return math.type(v) == "integer" and v >= a and (not b or v <= b) and v or nil end

local function is_finite_number(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function parse_uint(v, hi)
  if v == nil then return 0 end
  local n = type(v) == "number" and math.tointeger(v) or nil
  return n ~= nil and n >= 0 and (hi == nil or n <= hi) and n or nil
end

local function clamp_tracked(items, order, max_n)
  while #order > max_n do
    local oldest = table.remove(order, 1)
    if oldest ~= nil then items[oldest] = nil end
  end
end

local function error_text(err)
  local ok, msg = pcall(tostring, err)
  return ok and msg or "storage_error"
end

local function defer_spawn(ports, fn, on_fail)
  ports.defer(function()
    local ok, err = ports.spawn(fn)
    if not ok and on_fail then on_fail(err) end
  end)
end

-- 归一化与版本校验：未知高版本或损坏记录一律拒载，避免用空数据覆盖已有进度。
local function normalize_record(raw)
  if raw ~= nil and type(raw) ~= "table" then return nil, "corrupted_record" end
  -- 无版本号旧记录仅允许按 v1 兼容迁移，高版本或非法类型一律拒载。
  if raw ~= nil and raw.schema_version ~= nil and not exact_int(raw.schema_version, 1, SCHEMA_VERSION) then
    return nil, "unsupported_schema_version"
  end
  local levels = {}
  for _, item in ipairs(UPGRADE_LIMITS) do levels[item.key] = 0 end
  local rec = {
    schema_version = SCHEMA_VERSION, revision = 0, gold_beans = 0, paradise_coins = 0,
    lifetime_kill_count = 0, lifetime_revive_count = 0, permanent_levels = levels,
    processed_requests = {}, processed_request_order = {},
    processed_leaderboard_deltas = {}, processed_leaderboard_delta_order = {},
  }
  if raw == nil then return rec, nil end
  rec.revision = raw.revision == nil and 0 or exact_int(raw.revision, 0)
  if rec.revision == nil then return nil, "invalid_field:revision" end
  for _, f in ipairs(COUNT_FIELDS) do
    rec[f] = parse_uint(raw[f], MAX_SCORE)
    if rec[f] == nil then return nil, "invalid_field:" .. f end
  end
  if raw.permanent_levels ~= nil then
    if type(raw.permanent_levels) ~= "table" then return nil, "invalid_field:permanent_levels" end
    for _, item in ipairs(UPGRADE_LIMITS) do
      levels[item.key] = parse_uint(raw.permanent_levels[item.key], item.max)
      if levels[item.key] == nil then return nil, "invalid_field:permanent_levels" end
    end
  end
  local ok, err = copy_tables(rec, raw, RECORD_TABLES, "invalid_field:")
  return ok and rec or nil, err
end

---@class SnakePersistence
---@field _account_store? table
---@field _stores table<string, table?>
---@field _archive? table
---@field _archive_states table<string, SnakeArchiveState>
---@field _archive_backoff_s number
---@field _archive_max_failures integer
---@field _max_retries integer
---@field _max_errors integer
---@field _max_processed_requests integer
---@field _auto_delta_seq integer
---@field _pending_leaderboard_deltas table<string, SnakePendingLeaderboardDelta>
---@field _records table<string, SnakeAccountRecord>
---@field _record_orders table<string, integer>
---@field _next_record_order integer
---@field _loads table<string, SnakeAccountLoad>
---@field _is_session_alive? fun(): boolean
---@field _statuses table<string, string>
---@field _errors table[]
local Persistence = { SCHEMA_VERSION = SCHEMA_VERSION, STATUS = STATUS }
Persistence.__index = Persistence

local function new_archive_item()
  return {
    configured = true, loaded = false, base = 0, delta = 0, dirty = false,
    load_failures = 0, next_load_at = 0.0, write_failures = 0, next_write_at = 0.0,
  }
end

local function new_archive_state(aid, player, is_current)
  local items = {}
  for _, board in ipairs(LEADERBOARD_BOARDS) do items[board] = new_archive_item() end
  return {
    account_id = aid, player = player, is_current = is_current, active = true,
    epoch = 0, next_seq = 0, items = items, processed = {}, processed_order = {},
    pending_by_board = { [KILLS_BOARD] = {}, [REVIVES_BOARD] = {} },
  }
end

local function parse_archive_count(raw)
  if raw == nil then return 0 end
  if type(raw) ~= "number" or raw ~= raw or raw == math.huge or raw == -math.huge then return nil end
  if raw < 0 or raw > MAX_SCORE or raw ~= math.floor(raw) then return nil end
  return math.tointeger(raw)
end

local function archive_total(item)
  return math.min(MAX_SCORE, item.base + item.delta)
end

local function is_archive_not_configured(reason)
  return type(reason) == "string" and reason:sub(1, #ARCHIVE_NOT_CONFIGURED_PREFIX) == ARCHIVE_NOT_CONFIGURED_PREFIX
end

local function player_user_id(player)
  if player == nil then return nil end
  local ok, value = pcall(function() return player.UserId end)
  if not ok or value == nil then return nil end
  local text = tostring(value)
  return #text > 0 and text or nil
end

---@param options? table
---@return SnakePersistence
function Persistence.new(options)
  options = options or {}
  local archive = options.archive
  if type(archive) ~= "table" then archive = nil end
  return setmetatable({
    _account_store = options.account_store,
    _archive = archive,
    _archive_states = {},
    _archive_backoff_s = is_finite_number(options.archive_backoff_s) and math.max(0, options.archive_backoff_s)
      or DEFAULT_ARCHIVE_BACKOFF_S,
    _archive_max_failures = exact_int(options.archive_max_failures, 0) or DEFAULT_ARCHIVE_FAILURES,
    _max_retries = exact_int(options.max_retries, 0) or DEFAULT_MAX_RETRIES,
    _max_errors = exact_int(options.max_errors, 1) or DEFAULT_MAX_ERRORS,
    _max_processed_requests = exact_int(options.max_processed_requests, 1) or LIMITS.MAX_TRACKED_REQUESTS,
    _auto_delta_seq = 0, _pending_leaderboard_deltas = {},
    _records = {}, _record_orders = {}, _next_record_order = 0, _loads = {},
    _is_session_alive = options.is_session_alive, _statuses = {}, _errors = {},
  }, Persistence)
end

function Persistence:_record_error(op, aid, key, err, attempt, max_attempts)
  self._errors[#self._errors + 1] = {
    op = op, account_id = aid, key = key,
    attempt = attempt or 1, max_attempts = max_attempts or 1, error = error_text(err),
  }
  while #self._errors > self._max_errors do table.remove(self._errors, 1) end
end

function Persistence:_fail_once(op, aid, key, err)
  self:_record_error(op, aid, key, err)
  return false, nil, err
end

function Persistence:_is_current(fn)
  return (not self._is_session_alive or self._is_session_alive()) and (not fn or fn())
end

function Persistence:_with_retry(op, aid, key, fn, is_current)
  if not self:_is_current(is_current) then return false, nil, "stale_task" end
  local max_n, last_err = self._max_retries + 1, nil
  for i = 1, max_n do
    local called, ok, value, err = pcall(fn)
    if not self:_is_current(is_current) then return false, nil, "stale_task" end
    if called and ok then return true, value, nil end
    last_err = error_text((called and err or ok) or "storage_error")
    self:_record_error(op, aid, key, last_err, i, max_n)
  end
  return false, nil, last_err
end

---@return string
function Persistence:get_status(aid) return self._statuses[aid] or STATUS.UNLOADED end

---@return SnakeAccountContext?
function Persistence:get_account_context(aid)
  local rec = self._records[aid]
  if rec == nil then return nil end
  local levels, revives = {}, rec.lifetime_revive_count or 0
  for _, item in ipairs(UPGRADE_LIMITS) do levels[item.key] = rec.permanent_levels[item.key] or 0 end
  for _, e in pairs(self._pending_leaderboard_deltas) do
    if e.account_id == aid and e.board == REVIVES_BOARD and not e.local_committed
      and not rec.processed_leaderboard_deltas[e.delta_id] and e.state.active
    then
      revives = math.min(revives + e.delta, MAX_SCORE)
    end
  end
  return {
    gold_beans = rec.gold_beans, paradise_coins = rec.paradise_coins,
    lifetime_revive_count = revives, permanent_levels = levels,
  }
end

function Persistence:get_receipt(aid, rid)
  local r = self._records[aid]
  return r ~= nil and deep_copy(r.processed_requests[rid]) or nil
end

function Persistence:get_errors() return deep_copy(self._errors) end

-- 档案版本按真源提交增长；同版本的读写响应按请求顺序安装，兼容无版本存档与外部刷新。
function Persistence:_install_record(aid, rec, order)
  local cur = self._records[aid]
  if not cur or rec.revision > cur.revision or (rec.revision == cur.revision and order >= self._record_orders[aid]) then
    self._records[aid], self._record_orders[aid] = rec, order
  end
  return self._records[aid]
end

-- 统一同步/异步读档管线：缺键时载入默认档，不主动写回。
function Persistence:_run_load(aid, is_current, async_driver)
  if not self:_is_current(is_current) then return false, nil, "stale_task" end
  if not valid_aid(aid) then return false, nil, "invalid_account_id" end
  local prev = self._loads[aid]
  self._next_record_order = self._next_record_order + 1
  local load = {
    account_id = aid, order = self._next_record_order,
    previous_status = prev and prev.previous_status or self:get_status(aid),
  }
  load.is_current = function() return self._loads[aid] == load and self:_is_current(is_current) end
  self._loads[aid], self._statuses[aid] = load, STATUS.LOADING
  local function read()
    local st = self._account_store
    if not load.is_current() then return false, nil, "stale_task" end
    if not st or not st.get_async then return self:_fail_once("get_async", aid, aid, "account_store_unavailable") end
    return self:_with_retry("get_async", aid, aid, function() return st.get_async(aid) end, load.is_current)
  end
  local function finish(ok, raw, err)
    if not load.is_current() then return false, nil, "stale_task" end
    self._loads[aid] = nil
    local called, rec, norm_err = ok, nil, err
    if ok then called, rec, norm_err = pcall(normalize_record, raw) end
    if not ok or not called or rec == nil then
      self._statuses[aid] = STATUS.LOAD_FAILED
      if not ok then return false, nil, err end
      return self:_fail_once("normalize_record", aid, aid, called and norm_err or error_text(rec))
    end
    self._statuses[aid] = STATUS.LOADED
    return true, deep_copy(self:_install_record(aid, rec, load.order)), nil
  end
  if async_driver then return async_driver(read, finish) end
  return finish(read())
end

function Persistence:load_account(aid, is_current) return self:_run_load(aid, is_current) end

function Persistence:cancel_load(aid)
  local load = self._loads[aid]
  if load then self._loads[aid], self._statuses[aid] = nil, load.previous_status end
end

-- 统一 DataStore UpdateAsync 原子读写管道（服务账号存档）。
function Persistence:_atomic_update(aid, key, mutate, is_current)
  local op, tr_op, res_op, norm = "update_async", "update_transform", "normalize_result", normalize_record
  local store, src = self._account_store, "not_submitted"
  local function fail(err_op, reason, aborted)
    self:_record_error(err_op, aid, key, reason)
    return false, nil, reason, aborted, src
  end
  if not store or not store.update_async then return fail(op, "account_store_unavailable", false) end
  if type(mutate) ~= "function" then return false, nil, "invalid_transform", false, src end
  local proposed, last_seen, did_abort, tr_err = false, nil, false, nil
  local function abort_with(reason)
    tr_err, did_abort = reason, true
    return nil
  end
  local function wrapped_transform(current_raw, key_info)
    -- UpdateAsync 冲突重试会重入 transform，每轮必须重置临时状态。
    last_seen, proposed, did_abort, tr_err = nil, false, false, nil
    if not self:_is_current(is_current) then return nil end
    local base, norm_err = norm(current_raw)
    if base == nil then return abort_with(norm_err) end
    last_seen = deep_copy(base)
    local nw = mutate(deep_copy(base), key_info)
    if nw == nil then return abort_with(nil) end
    ---@cast base SnakeAccountRecord
    local write_err
    nw, write_err = normalize_record(nw)
    if nw == nil then return abort_with(write_err) end
    clamp_tracked(nw.processed_requests, nw.processed_request_order, self._max_processed_requests)
    clamp_tracked(nw.processed_leaderboard_deltas, nw.processed_leaderboard_delta_order, self._max_processed_requests)
    if base.revision == math.maxinteger then return abort_with("account_revision_exhausted") end
    nw.revision = base.revision + 1
    proposed = true
    return nw
  end
  local ok, result, err = self:_with_retry(op, aid, key, function()
    proposed = false
    local called, wrote, value, write_err = pcall(store.update_async, key, wrapped_transform)
    if called and wrote and proposed and value ~= nil then
      src = "committed"
    elseif proposed then
      src = "uncertain"
    end
    if not called then error(wrote, 0) end
    return wrote, value, write_err
  end, is_current)
  if not ok then return false, nil, err, false, src end
  if tr_err ~= nil then return fail(tr_op, tr_err, true) end
  if did_abort or result == nil then return true, last_seen, nil, true, src end
  local normalized, norm_err = norm(result)
  if normalized == nil then return fail(res_op, norm_err, false) end
  return true, normalized, nil, false, src
end

-- 原子更新账号存档：仅允许已加载账号写回；transform 须无副作用以兼容冲突重入。
function Persistence:update_account(aid, transform_fn, is_current)
  if not self:_is_current(is_current) then return false, nil, "stale_task", false end
  if not valid_aid(aid) then return false, nil, "invalid_account_id", false end
  if self:get_status(aid) ~= STATUS.LOADED then
    self:_record_error("update_account", aid, aid, "account_not_loaded")
    return false, nil, "account_not_loaded", false
  end
  self._next_record_order = self._next_record_order + 1
  local order = self._next_record_order
  local ok, val, err, aborted, src = self:_atomic_update(aid, aid, transform_fn, is_current)
  if not ok then return false, nil, err, aborted, src end
  if val ~= nil then self:_install_record(aid, val, order) end
  return true, deep_copy(self._records[aid]), nil, aborted, src
end

local function archive_now(self)
  local fn = self._archive and self._archive.now
  if type(fn) ~= "function" then return 0.0 end
  local ok, value = pcall(fn)
  return ok and is_finite_number(value) and value or 0.0
end

function Persistence:_archive_live(state, is_current)
  if not state.active then return false end
  return self:_is_current(state.is_current) and self:_is_current(is_current)
end

function Persistence:_archive_guard(state, epoch, is_current)
  return function()
    return state.active and state.epoch == epoch and self:_archive_live(state, is_current)
  end
end

function Persistence:open_archive_session(aid, player, is_current)
  if not valid_aid(aid) or player == nil then return nil, "invalid_archive_player" end
  local previous = self._archive_states[aid]
  if previous then
    previous.active, previous.epoch = false, previous.epoch + 1
    self:_retire_state_entries(previous)
  end
  local state = new_archive_state(aid, player, is_current)
  self._archive_states[aid] = state
  return state
end

function Persistence:get_archive_state(aid)
  local state = self._archive_states[aid]
  if state and state.active then return state end
  return nil
end

function Persistence:_retire_state_entries(state)
  for key, entry in pairs(self._pending_leaderboard_deltas) do
    if entry.state == state then
      self._pending_leaderboard_deltas[key] = nil
      entry.done = true
    end
  end
end

function Persistence:_retire_pending_entry(entry)
  if entry.done or not (entry.archive_committed and entry.local_committed) then return end
  entry.done = true
  local key = entry.account_id .. "\0" .. entry.delta_id
  if self._pending_leaderboard_deltas[key] == entry then self._pending_leaderboard_deltas[key] = nil end
end

function Persistence:_mark_archive_committed(state, board, max_seq)
  local list, write = state.pending_by_board[board], 0
  for i = 1, #list do
    local entry = list[i]
    if not entry.archive_committed and entry.seq <= max_seq then entry.archive_committed = true end
    self:_retire_pending_entry(entry)
    if not entry.archive_committed then
      write = write + 1
      list[write] = entry
    end
  end
  for i = write + 1, #list do list[i] = nil end
end

function Persistence:_reset_exhausted_backoff(item)
  if item.loaded then
    if item.write_failures > self._archive_max_failures then
      item.write_failures, item.next_write_at = 0, 0.0
    end
  elseif item.load_failures > self._archive_max_failures then
    item.load_failures, item.next_load_at = 0, 0.0
  end
end

function Persistence:_stage_leaderboard_delta(board, aid, delta, delta_id, is_current, state)
  if not self:_is_current(is_current) then return nil, "stale_task" end
  if not exact_int(delta, 1, MAX_SCORE) then return nil, "invalid_delta" end
  if BOARD_FIELDS[board] == nil then return nil, "unknown_leaderboard" end
  if not valid_aid(aid) then return nil, "invalid_account_id" end
  state = state or self._archive_states[aid]
  if not state or not state.active or not self:_archive_live(state, is_current) then
    return nil, "archive_session_unavailable"
  end
  if delta_id == nil then
    self._auto_delta_seq = self._auto_delta_seq + 1
    delta_id = "auto:" .. tostring(self._auto_delta_seq)
  elseif type(delta_id) ~= "string" or #delta_id == 0 or #delta_id > LIMITS.MAX_STRING_BYTES
    or delta_id:find("\0", 1, true)
  then
    return nil, "invalid_delta_id"
  end
  local existing = state.processed[delta_id]
  if existing then
    if existing.board ~= board or existing.delta ~= delta then return nil, "delta_id_conflict" end
    return existing, nil, false
  end
  state.next_seq = state.next_seq + 1
  local entry = {
    board = board, account_id = aid, delta = delta, delta_id = delta_id, state = state, seq = state.next_seq,
    archive_committed = false, local_committed = false,
  }
  state.processed[delta_id], state.processed_order[#state.processed_order + 1] = entry, delta_id
  clamp_tracked(state.processed, state.processed_order, self._max_processed_requests)
  state.pending_by_board[board][#state.pending_by_board[board] + 1] = entry
  self._pending_leaderboard_deltas[aid .. "\0" .. delta_id] = entry
  local item = state.items[board]
  if item.configured ~= false then
    self:_reset_exhausted_backoff(item)
    item.delta = math.min(MAX_SCORE - item.base, item.delta + delta)
    item.dirty = item.delta > 0
    if item.delta == 0 and item.base >= MAX_SCORE then entry.archive_committed = true end
  end
  self:_retire_pending_entry(entry)
  return entry, nil, true
end

function Persistence:_load_archive_item(state, board, item, now, is_current)
  local port = self._archive
  if not port or type(port.resolve_id) ~= "function" or type(port.read) ~= "function" then
    return false, "archive_service_unavailable"
  end
  local spec = BOARD_ARCHIVES[board]
  local function fail(reason)
    item.load_failures = item.load_failures + 1
    item.next_load_at = now + self._archive_backoff_s * item.load_failures
    self:_record_error("archive_get", state.account_id, spec.name, reason)
    return false, reason
  end
  local id = item.id
  if id == nil then
    local called, resolved, resolve_err = pcall(port.resolve_id, spec.name)
    if not called then return fail(error_text(resolved)) end
    if resolved == nil and resolve_err ~= nil and not is_archive_not_configured(resolve_err) then
      return fail(error_text(resolve_err))
    end
    if resolved == nil then
      item.configured, item.loaded, item.delta, item.dirty = false, false, 0, false
      item.load_failures, item.next_load_at = 0, 0.0
      self:_mark_archive_committed(state, board, state.next_seq)
      return true, "archive_not_configured"
    end
    id = type(resolved) == "number" and math.tointeger(resolved) or nil
    if id == nil or id < 0 then return fail("invalid_archive_id") end
    item.id = id
  end
  local guard = self:_archive_guard(state, state.epoch, is_current)
  local called, ok, raw, read_err = pcall(port.read, state.player, id, guard)
  if not state.active or state.epoch ~= state.last_operation_epoch then return false, "stale_task" end
  if not guard() then return false, "stale_task" end
  local value = called and ok and parse_archive_count(raw) or nil
  if value ~= nil then
    item.base, item.loaded, item.load_failures, item.next_load_at = value, true, 0, 0.0
    return true, nil
  end
  local reason = called and (ok and "invalid_archive_value" or error_text(read_err)) or error_text(ok)
  return fail(reason)
end

function Persistence:_write_archive_item(state, board, item, now, is_current)
  if item.configured == false then
    self:_mark_archive_committed(state, board, state.next_seq)
    return true, nil
  end
  if not item.loaded then return false, "archive_not_loaded" end
  if not item.dirty or item.delta <= 0 then
    self:_mark_archive_committed(state, board, state.next_seq)
    return true, nil
  end
  local port = self._archive
  if not port or type(port.write) ~= "function" then return false, "archive_service_unavailable" end
  local sent_delta = item.delta
  local value = assert(math.tointeger(math.min(MAX_SCORE, item.base + sent_delta)))
  local max_seq = state.next_seq
  local guard = self:_archive_guard(state, state.epoch, is_current)
  local called, ok, write_err = pcall(port.write, state.player, item.id, value, guard)
  if not state.active or state.epoch ~= state.last_operation_epoch or not guard() then return false, "stale_task" end
  if called and ok then
    item.base = value
    item.delta = math.max(0, item.delta - sent_delta)
    item.dirty = item.delta > 0
    item.write_failures, item.next_write_at = 0, 0.0
    self:_mark_archive_committed(state, board, max_seq)
    return true, nil
  end
  local reason = called and error_text(write_err) or error_text(ok)
  item.write_failures = item.write_failures + 1
  item.next_write_at = now + self._archive_backoff_s * item.write_failures
  self:_record_error("archive_set", state.account_id, BOARD_ARCHIVES[board].name, reason)
  return false, reason
end

function Persistence:_persist_local_entry(entry, is_current)
  if entry.local_committed then return true, nil end
  local board, aid, delta, delta_id = entry.board, entry.account_id, entry.delta, entry.delta_id
  local field = BOARD_FIELDS[board]
  ---@type { total: number, duplicate: boolean, conflict?: boolean }?
  local outcome = nil
  local ok, updated, err, _, src = self:update_account(aid, function(rec)
    outcome = nil
    local pd, po = rec.processed_leaderboard_deltas, rec.processed_leaderboard_delta_order
    local ex = pd[delta_id]
    if ex ~= nil then
      local bad = type(ex) ~= "table" or ex.board ~= board or ex.delta ~= delta
      outcome = { total = rec[field], duplicate = not bad, conflict = bad or nil }
      return nil
    end
    local nv = assert(math.tointeger(math.min(MAX_SCORE, rec[field] + delta)))
    rec[field], pd[delta_id], po[#po + 1] = nv, { board = board, delta = delta, value = nv }, delta_id
    outcome = { total = nv, duplicate = false }
    return rec
  end, function() return self:_archive_live(entry.state, is_current) end)
  if src == "committed" or (outcome and outcome.duplicate) then entry.local_committed = true end
  if outcome then entry.local_total = math.max(outcome.total, updated and updated[field] or outcome.total) end
  if not ok or not updated or not outcome or (not outcome.conflict and not entry.local_committed) then
    return false, err or "leaderboard_source_unconfirmed"
  end
  if outcome.conflict then entry.local_committed = false; return false, "delta_id_conflict" end
  self:_retire_pending_entry(entry)
  return true, nil
end

function Persistence:_flush_archive_state(state, is_current, now, force, load_all)
  if not state.active or not self:_archive_live(state, is_current) then return false, "stale_task" end
  now = is_finite_number(now) and now or archive_now(self)
  local port = self._archive
  if not port then return false, "archive_service_unavailable" end
  state.epoch = state.epoch + 1
  state.last_operation_epoch = state.epoch
  local epoch = state.epoch
  local all_ok, last_err = true, nil
  local function stale()
    return not state.active or state.epoch ~= epoch or not self:_archive_live(state, is_current)
  end
  for _, board in ipairs(LEADERBOARD_BOARDS) do
    local item = state.items[board]
    if item.configured ~= false then
      local need_load = (item.dirty or load_all or item.load_failures > 0) and not item.loaded
        and (force or item.load_failures <= self._archive_max_failures) and (force or now + 1e-9 >= item.next_load_at)
      if need_load then
        local ok, err = self:_load_archive_item(state, board, item, now, is_current)
        if stale() then return false, "stale_task" end
        if not ok then all_ok, last_err = false, err end
      end
      if item.configured ~= false and item.dirty then
        local can_write = item.loaded
          and (force or (item.write_failures <= self._archive_max_failures and now + 1e-9 >= item.next_write_at))
        if can_write then
          local ok, err = self:_write_archive_item(state, board, item, now, is_current)
          if stale() then return false, "stale_task" end
          if not ok then all_ok, last_err = false, err end
        elseif item.loaded then
          all_ok, last_err = false, last_err or "archive_write_backoff"
        elseif not need_load then
          all_ok, last_err = false, last_err or "archive_load_backoff"
        end
      end
    else
      self:_mark_archive_committed(state, board, state.next_seq)
    end
  end
  if stale() then return false, "stale_task" end
  local keys = {}
  for key, entry in pairs(self._pending_leaderboard_deltas) do
    if entry.state == state and not entry.done and not entry.local_committed then keys[#keys + 1] = key end
  end
  table.sort(keys)
  for _, key in ipairs(keys) do
    local entry = self._pending_leaderboard_deltas[key]
    if entry and entry.state == state and entry.archive_committed then
      local ok, err = self:_persist_local_entry(entry, is_current)
      if stale() then return false, "stale_task" end
      if not ok then all_ok, last_err = false, err end
    end
  end
  return all_ok, last_err
end

---@return boolean, integer?, string?
function Persistence:record_leaderboard_delta(board, aid, delta, delta_id, is_current)
  local state = self:get_archive_state(aid)
  local entry, err = self:_stage_leaderboard_delta(board, aid, delta, delta_id, is_current, state)
  if entry == nil then return false, nil, err end
  local item = state.items[board]
  local ok, flush_err = self:_flush_archive_state(state, is_current, archive_now(self), false, false)
  if not ok then
    return false, archive_total(item), flush_err
  end
  return true, archive_total(item), nil
end

function Persistence:retry_pending_leaderboards(account_guard)
  local changed, keys = {}, {}
  for k in pairs(self._archive_states) do keys[#keys + 1] = k end
  table.sort(keys)
  local all_ok, last_err = true, nil
  for _, aid in ipairs(keys) do
    local state = self._archive_states[aid]
    if state and state.active then
      local guard = account_guard and account_guard(aid) or nil
      if not account_guard or guard then
        local before = {}
        for _, board in ipairs(LEADERBOARD_BOARDS) do before[board] = archive_total(state.items[board]) end
        local ok, err = self:_flush_archive_state(state, guard, archive_now(self), true, true)
        if not ok then
          if err ~= "account_loading" and err ~= "stale_task" then all_ok, last_err = false, err end
        else
          for _, board in ipairs(LEADERBOARD_BOARDS) do
            if before[board] ~= archive_total(state.items[board]) then changed[#changed + 1] = board end
          end
        end
      end
    end
  end
  return all_ok, last_err, changed
end

function Persistence:leaderboard_self(board, aid, index)
  local state = self:get_archive_state(aid)
  local item = state and state.items[board] or nil
  if not item or item.configured == false or not item.loaded then return nil end
  local value = archive_total(item)
  local entry = index.by_account[aid]
  if entry == nil and state.player ~= nil then
    local uid = player_user_id(state.player)
    if uid ~= nil then
      entry = index.by_account[uid]
      if entry == nil then
        local token = Kernel.AccountToken.encode(uid)
        if token ~= nil then entry = index.by_account[token] end
      end
    end
  end
  if entry ~= nil and entry.value == value and entry.rank ~= nil then
    return { ranked = true, rank = entry.rank, value = value }
  end
  -- 内嵌榜有同步延迟且只返回前列：保留本房最新累计值，但不凭未命中猜测名次。
  return { ranked = false, value = value, rank_unavailable = true }
end

---@param builder SpokeEffectBuilder
function Persistence:bind_account_gate(builder, aid, is_current, arena, ports)
  ---@type table?
  local loading = nil
  local refresh_required = self:get_status(aid) == STATUS.LOADED
  local synced, pulse, queue = false, Spoke.Trigger.new("AccountWork"), {}
  local function run_all(list)
    for _, fn in ipairs(list) do if is_current() then fn() end end
    return true
  end
  local U, F = STATUS.UNLOADED, STATUS.LOAD_FAILED
  local function needs_load()
    return refresh_required or self:get_status(aid) == U or self:get_status(aid) == F
  end
  local function submit(work)
    queue[#queue + 1] = work
    pulse:invoke()
    ports.flush()
  end
  local function sync_ctx()
    local ctx = self:get_account_context(aid)
    if not ctx then return false, "account_context_unavailable" end
    local called, ok, err = pcall(arena.sync_account_context, arena, aid, ctx)
    if not called then return false, "account_context_unavailable" end
    synced = ok == true
    return ok, err
  end
  local function start_load(req)
    synced = false
    refresh_required = false
    local started, _, err = self:_run_load(aid, is_current, function(read, finish)
      req.waiting, loading = req.waiting or (loading and loading.waiting) or {}, req
      local function complete(ok, raw, read_err)
        if not is_current() then
          req.ok, req.err = false, "stale_task"
          return
        end
        submit(function()
          local loaded, _, load_err = finish(ok, raw, read_err)
          if loading == req then loading = nil end
          req.ok, req.err = loaded, load_err
          if loaded then
            req.ok, req.err = sync_ctx()
            ports.resume_leaderboards(aid)
            if req.ok and #req.waiting > 0 then defer_spawn(ports, function() return run_all(req.waiting) end) end
          end
        end)
      end
      defer_spawn(ports, function()
        complete(read())
        return req.ok ~= false, req.err
      end, function(e) if req.ok == nil then complete(false, nil, e) end end)
      return true
    end)
    if not started then req.ok, req.err = false, err end
  end
  builder:call(Spoke.Reaction.new("AccountGate", function()
    local work = queue
    queue = {}
    run_all(work)
  end, { pulse }))
  builder:on_cleanup(function() queue, loading = {}, nil end)
  return {
    needs_load = needs_load,
    reload = function()
      local res = {}
      submit(function() start_load(res) end)
      return res.ok ~= false, res.err
    end,
    when_ready = function(work)
      local s = self:get_status(aid)
      if s == STATUS.LOADING then return false, "account_loading" end
      if s == STATUS.LOADED and synced and not refresh_required then return work() end
      submit(function()
        if needs_load() then
          start_load({ waiting = { work } })
        elseif loading then
          loading.waiting[#loading.waiting + 1] = work
        elseif synced or sync_ctx() then
          defer_spawn(ports, function() return run_all({ work }) end)
        end
      end)
      return true, nil
    end,
  }
end

-- 挂载会话级自定义存档写入器：数据面结束前只累计，脱离结算帧后异步写绝对值并有限退避重试。
---@param builder SpokeEffectBuilder
function Persistence:mount_leaderboard_worker(builder, options)
  local pulse, ports, is_active = Spoke.Trigger.new("LeaderboardWork"), options.ports, options.is_session_active
  local busy, queue, state_work = false, {}, {}
  local function current_time()
    if type(options.now) == "function" then
      local ok, value = pcall(options.now)
      if ok and is_finite_number(value) then return value end
    end
    return archive_now(self)
  end
  local function push(work)
    queue[#queue + 1] = work
    pulse:invoke()
  end
  local function dispatch()
    if busy or not is_active() or #queue == 0 then return end
    local work = table.remove(queue, 1)
    busy = true
    local function complete(ok, err)
      work.ok, work.err = ok, err
      if is_active() then
        busy = false
        pulse:invoke()
      end
    end
    defer_spawn(ports, function()
      local called, ok, err = pcall(work.run)
      if not called then ok, err = false, "host_task_failed" end
      complete(ok, err)
      if is_active() and work.after then work.after() end
      return ok, err
    end, function(err)
      if work.ok == nil then
        complete(false, err)
        if work.on_spawn_failed then work.on_spawn_failed(err) end
      end
    end)
  end
  builder:call(Spoke.Reaction.new("LeaderboardWrites", dispatch, { pulse }))
  builder:on_cleanup(function() queue, state_work = {}, {} end)
  local function enqueue_state(state, force, load_all)
    if not state.active then return end
    local active = state_work[state]
    if active then
      active.force = active.force or force
      active.load_all = active.load_all or load_all
      return
    end
    local work = { force = force, load_all = load_all }
    ---@cast work SnakeArchiveWork
    work.run = function()
      if state_work[state] == work then state_work[state] = nil end
      if not state.active or not is_active() then return true, nil end
      return self:_flush_archive_state(state, options.is_session_active, current_time(), work.force, work.load_all)
    end
    work.on_spawn_failed = function(err)
      if state_work[state] == work then state_work[state] = nil end
      self:_record_error("leaderboard_spawn", state.account_id, state.account_id, err)
    end
    state_work[state] = work
    push(work)
  end
  local function state_due(state, now)
    if not state.active or not self:_archive_live(state, options.is_session_active) then return false end
    for _, board in ipairs(LEADERBOARD_BOARDS) do
      local item = state.items[board]
      if item.configured ~= false then
        if not item.loaded then
          if (item.dirty or item.load_failures > 0)
            and item.load_failures <= self._archive_max_failures and now + 1e-9 >= item.next_load_at
          then
            return true
          end
        elseif item.dirty and item.write_failures <= self._archive_max_failures and now + 1e-9 >= item.next_write_at then
          return true
        end
      end
    end
    return false
  end
  local function schedule_due()
    local now = current_time()
    local any_due = false
    for _, state in pairs(self._archive_states) do
      if state_due(state, now) then any_due = true; break end
    end
    if not any_due then return end
    local ids = {}
    for aid in pairs(self._archive_states) do ids[#ids + 1] = aid end
    table.sort(ids)
    for _, aid in ipairs(ids) do
      local state = self._archive_states[aid]
      if state and state_due(state, now) then enqueue_state(state, false) end
    end
  end
  return {
    retry_pending = function()
      local work = { run = function()
        local ok, err = self:retry_pending_leaderboards(options.account_guard)
        return ok, err
      end }
      push(work)
      ports.flush()
      return work.ok ~= false, work.err
    end,
    resume_after_load = function(aid)
      local ep = options.player_epoch(aid)
      if not ep or not ep.is_current() then return end
      local state = self:get_archive_state(aid)
      if not state or state.player ~= ep.player then
        state = self:open_archive_session(aid, ep.player, ep.is_current)
      end
      enqueue_state(state, true, true)
    end,
    observe = function(events)
      local touched, spawns, ordinals = {}, nil, nil
      for _, ev in ipairs(events) do
        local is_d = ev.event_type == Protocol.EVENT_TYPES.LEADERBOARD_DELTA
        local is_s = ev.event_type == Protocol.EVENT_TYPES.SPAWN and ev.kind == Protocol.ENTITY_KINDS.PLAYER
        local aid = ev.account_id
        local ep = (is_d or is_s) and options.player_epoch(aid) or nil
        if ep and ep.is_current() then
          if is_s then
            spawns = spawns or {}
            spawns[#spawns + 1] = ep
          elseif is_d and type(aid) == "string" then
            local state = self:get_archive_state(aid)
            if not state or state.player ~= ep.player then
              state = self:open_archive_session(aid, ep.player, ep.is_current)
            end
            local p = string.format("ld:%s:%s:%s:%s:", options.run_nonce, ev.board, tostring(ev.tick), aid)
            ordinals = ordinals or {}
            ordinals[p] = (ordinals[p] or 0) + 1
            local entry, _, new = self:_stage_leaderboard_delta(
              ev.board, aid, ev.delta, p .. ordinals[p], options.is_session_active, state
            )
            if entry and new then touched[state] = true end
          end
        end
      end
      local states = {}
      for state in pairs(touched) do states[#states + 1] = state end
      table.sort(states, function(l, r) return l.account_id < r.account_id end)
      for _, state in ipairs(states) do enqueue_state(state, false) end
      if spawns then
        push({ run = function() return true, nil end, after = function()
          local on_spawn = options.on_player_spawn
          if on_spawn and is_active() then
            for _, ep in ipairs(spawns) do if ep.is_current() then on_spawn(ep) end end
          end
        end })
      end
    end,
    advance = function() schedule_due() end,
    player_left = function(aid)
      local state = self._archive_states[aid]
      if not state then return true, nil end
      local ok, err = true, nil
      if state.active then
        ok, err = self:_flush_archive_state(state, nil, current_time(), true, false)
      end
      state.active, state.epoch = false, state.epoch + 1
      self:_retire_state_entries(state)
      if self._archive_states[aid] == state then self._archive_states[aid] = nil end
      return ok, err
    end,
    flush_pending = function()
      local ids = {}
      for aid in pairs(self._archive_states) do ids[#ids + 1] = aid end
      table.sort(ids)
      local all_ok, failed = true, nil
      for _, aid in ipairs(ids) do
        local state = self._archive_states[aid]
        if state and state.active then
          local ok, err = self:_flush_archive_state(state, nil, current_time(), true, false)
          state.active, state.epoch = false, state.epoch + 1
          self:_retire_state_entries(state)
          if not ok and err ~= "stale_task" then all_ok, failed = false, err end
        end
      end
      self._archive_states = {}
      return all_ok, failed
    end,
  }
end

function Persistence:dispose()
  self._account_store, self._archive, self._auto_delta_seq = nil, nil, 0
  self._archive_states, self._pending_leaderboard_deltas, self._loads, self._statuses = {}, {}, {}, {}
  self._records, self._record_orders = {}, {}
end

return Persistence
