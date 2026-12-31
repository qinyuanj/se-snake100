-- 离线 SE 服务替身：模拟 DataStore、OrderedDataStore、Archive、Rank、Commodity、Task 与 Players。
local FakeServices = {}

local function class()
  local c = {}
  c.__index = c
  return c
end

local function deep_copy(value)
  if type(value) ~= "table" then return value end
  local copy = {}
  for key, item in pairs(value) do copy[key] = deep_copy(item) end
  return copy
end

local Connection, Signal, DataStore = class(), class(), class()
local DataStoreSvc, CommoditySvc, TaskSvc, PlayersSvc = class(), class(), class(), class()
local ArchiveSvc, RankSvc = class(), class()

function Connection:Disconnect() self.Connected, self._fn = false, nil end

function Signal.new() return setmetatable({ _connections = {} }, Signal) end

function Signal:Connect(fn)
  assert(type(fn) == "function", "Signal:Connect 需要函数")
  local conn = setmetatable({ Connected = true, _fn = fn }, Connection)
  self._connections[#self._connections + 1] = conn
  return conn
end

function Signal:Fire(...)
  for i = 1, #self._connections do
    local conn = self._connections[i]
    if conn.Connected and conn._fn ~= nil then conn._fn(...) end
  end
end

function Signal:listener_count()
  local count = 0
  for i = 1, #self._connections do
    if self._connections[i].Connected then count = count + 1 end
  end
  return count
end

local function consume_failure(store, field, err_msg)
  if store[field] > 0 then
    store[field] = store[field] - 1
    error(err_msg)
  end
end

local function check_ordered_int(store, value)
  if store.ordered and math.type(value) ~= "integer" then error("ordered_value_must_be_integer") end
end

function DataStore.new(name, scope, ordered)
  return setmetatable({
    name = name, scope = scope or "global", ordered = ordered == true, data = {}, versions = {}, calls = {},
    get_failures = 0, set_failures = 0, update_failures = 0, update_failures_after_write = 0,
    reverse_ties = false, conflict_retries = 0,
  }, DataStore)
end

function DataStore:_record(op, key, value, options)
  self.calls[#self.calls + 1] = { op = op, key = key, value = deep_copy(value), options = options }
  if self.on_call ~= nil then self.on_call(op, key, value) end
end

function DataStore:_write_value(key, value)
  check_ordered_int(self, value)
  self.data[key], self.versions[key] = deep_copy(value), (self.versions[key] or 0) + 1
  return self.versions[key]
end

function DataStore:GetAsync(key, options)
  self:_record("GetAsync", key, nil, options)
  consume_failure(self, "get_failures", "simulated_get_error")
  return deep_copy(self.data[key]), nil
end

function DataStore:SetAsync(key, value)
  self:_record("SetAsync", key, value)
  check_ordered_int(self, value)
  consume_failure(self, "set_failures", "simulated_set_error")
  return tostring(self:_write_value(key, value)), nil
end

function DataStore:UpdateAsync(key, transform_fn)
  self:_record("UpdateAsync", key, nil)
  consume_failure(self, "update_failures", "simulated_update_error")
  local new_value = nil
  for _ = 1, 1 + self.conflict_retries do new_value = transform_fn(deep_copy(self.data[key]), nil) end
  if new_value == nil then return nil, nil end
  self:_write_value(key, new_value)
  consume_failure(self, "update_failures_after_write", "simulated_timeout_after_write")
  return deep_copy(new_value), nil
end

function DataStore:GetSortedAsync(asc, ps, lo, hi)
  self:_record("GetSortedAsync", "", { ascending = asc, page_size = ps, min_value = lo, max_value = hi })
  local entries = {}
  for key, value in pairs(self.data) do
    if (lo == nil or value >= lo) and (hi == nil or value <= hi) then
      entries[#entries + 1] = { Key = key, Scope = self.scope, Value = value }
    end
  end
  table.sort(entries, function(a, b)
    if a.Value ~= b.Value then
      if asc then return a.Value < b.Value end
      return a.Value > b.Value
    end
    if self.reverse_ties then return a.Key > b.Key end
    return a.Key < b.Key
  end)

  local limit = (ps ~= nil and ps > 0) and ps or 100
  if self.max_page_size ~= nil and limit > self.max_page_size then limit = self.max_page_size end
  local total, cursor, pages = #entries, 1, { IsFinished = #entries <= limit }

  function pages.GetCurrentPage()
    self:_record("GetCurrentPage", "", nil)
    local slice = {}
    for i = cursor, math.min(total, cursor + limit - 1) do slice[#slice + 1] = deep_copy(entries[i]) end
    return slice
  end

  function pages.AdvanceToNextPageAsync()
    if pages.IsFinished then return false end
    cursor, pages.IsFinished = cursor + limit, cursor + limit * 2 - 1 >= total
    return true
  end

  return pages
end

local function open_store(bucket, name, scope, ordered)
  local key = tostring(scope or "global") .. "::" .. tostring(name)
  if bucket[key] == nil then bucket[key] = DataStore.new(name, scope, ordered) end
  return bucket[key]
end

function DataStoreSvc.new() return setmetatable({ stores = {}, ordered_stores = {} }, DataStoreSvc) end

function DataStoreSvc:GetDataStore(name, scope) return open_store(self.stores, name, scope, false) end

function DataStoreSvc:GetOrderedDataStore(name, scope) return open_store(self.ordered_stores, name, scope, true) end

function CommoditySvc.new()
  return setmetatable({
    goods = {}, GoodsPurchaseCompleted = Signal.new(), prompt_calls = {}, auto_complete = false,
  }, CommoditySvc)
end

function CommoditySvc:register_goods(raw_id, info) self.goods[raw_id] = deep_copy(info) end

function CommoditySvc:GetGoodsInfo(goods_id) return deep_copy(self.goods[goods_id]) end

function CommoditySvc:ShowGoodsPurchasePanel(player, raw_goods_id, show_time)
  self.prompt_calls[#self.prompt_calls + 1] = { player = player, raw_goods_id = raw_goods_id, show_time = show_time }
  if self.on_prompt ~= nil then self.on_prompt(player, raw_goods_id, show_time) end
  if self.prompt_error ~= nil then error(self.prompt_error) end
  if self.auto_complete then self.GoodsPurchaseCompleted:Fire(raw_goods_id, 1, player) end
end

function CommoditySvc:complete_purchase(id, n, p) self.GoodsPurchaseCompleted:Fire(id, n or 1, p) end

function ArchiveSvc.new()
  local names = {}
  for _, entry in ipairs({
    { "全服击杀数", 1001 }, { "全服复活数", 1002 },
  }) do names[entry[1]] = entry[2] end
  return setmetatable({
    names = names, data = {}, calls = {}, get_failures = {}, set_failures = {},
    on_get = nil, on_set = nil,
  }, ArchiveSvc)
end

local function archive_player_uid(player)
  if player == nil then return "" end
  local ok, value = pcall(function() return player.UserId end)
  if ok and value ~= nil then return tostring(value) end
  return tostring(player)
end

function ArchiveSvc:GetCustomArchiveIdByName(name)
  self.calls[#self.calls + 1] = { op = "id", name = name }
  if self.on_resolve ~= nil then self.on_resolve(name) end
  return self.names[name]
end

function ArchiveSvc:GetCustomArchive(player, id)
  local uid = archive_player_uid(player)
  self.calls[#self.calls + 1] = { op = "get", player = player, uid = uid, id = id }
  if self.on_get ~= nil then self.on_get(player, id) end
  local left = self.get_failures[id] or self.get_failures["*"] or 0
  if left > 0 then
    if self.get_failures[id] ~= nil then self.get_failures[id] = left - 1 else self.get_failures["*"] = left - 1 end
    error("simulated_archive_get_error", 0)
  end
  return deep_copy(self.data[id] and self.data[id][uid] or nil)
end

function ArchiveSvc:SetCustomArchive(player, id, value)
  local uid = archive_player_uid(player)
  local call = { op = "set", player = player, uid = uid, id = id, value = value, ok = false }
  self.calls[#self.calls + 1] = call
  if self.on_set ~= nil then self.on_set(player, id, value) end
  local left = self.set_failures[id] or self.set_failures["*"] or 0
  if left > 0 then
    if self.set_failures[id] ~= nil then self.set_failures[id] = left - 1 else self.set_failures["*"] = left - 1 end
    error("simulated_archive_set_error", 0)
  end
  self.data[id] = self.data[id] or {}
  self.data[id][uid] = value
  call.ok = true
end

function ArchiveSvc:value(id, uid) return self.data[id] and self.data[id][tostring(uid)] end

function RankSvc.new()
  return setmetatable({
    lists = {}, calls = {}, on_query = nil, failure = nil, archive_service = nil, task_service = nil, max_rows = 50,
  }, RankSvc)
end

function RankSvc:set_rows(rank_type, key, rows)
  self.lists[tostring(rank_type) .. "\0" .. tostring(key)] = deep_copy(rows)
end

function RankSvc:bind(archive_service, task_service)
  self.archive_service, self.task_service = archive_service, task_service
end

function RankSvc:_archive_rows(key)
  if self.archive_service == nil then return nil end
  local id = math.tointeger(tonumber(key))
  if id == nil or tostring(id) ~= tostring(key) then return nil end
  local rows = {}
  for uid, score in pairs(self.archive_service.data[id] or {}) do
    if math.type(score) == "integer" and score >= 0 then
      rows[#rows + 1] = { rank_key = tostring(uid), score = score }
    end
  end
  table.sort(rows, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    return a.rank_key < b.rank_key
  end)
  for i = 1, #rows do rows[i].ranking = i end
  return rows
end

function RankSvc:GetEmbedRankListAsync(rank_type, key, reverse)
  local task_depth = self.task_service and self.task_service:in_task() and 1 or 0
  self.calls[#self.calls + 1] = {
    rank_type = rank_type, key = key, reverse = reverse, task_depth = task_depth,
  }
  if self.on_query ~= nil then self.on_query(rank_type, key, reverse) end
  if self.failure ~= nil then error(self.failure, 0) end
  if self.task_service ~= nil and task_depth <= 0 then error("RankService_requires_coroutine", 0) end
  local lookup = tostring(rank_type) .. "\0" .. tostring(key)
  local rows = self.lists[lookup]
  if rows == nil and rank_type == "archive" then rows = self:_archive_rows(key) end
  rows = deep_copy(rows or {})
  local limit = self.max_rows
  for i = limit + 1, #rows do rows[i] = nil end
  return rows
end

-- 离线 Task 替身同步执行到调用返回，并记录当前协程是否处于 Task:Spawn 上下文内。
function TaskSvc.new()
  return setmetatable({
    depth = 0, spawn_calls = 0, _inside = setmetatable({}, { __mode = "k" }),
  }, TaskSvc)
end

function TaskSvc:in_task() return self._inside[coroutine.running()] == true end

function TaskSvc:Spawn(fn)
  assert(type(fn) == "function", "Task:Spawn 需要函数")
  self.spawn_calls, self.depth = self.spawn_calls + 1, self.depth + 1
  local task = coroutine.running()
  local previous = self._inside[task]
  self._inside[task] = true
  local ok, err = pcall(fn)
  self._inside[task] = previous
  self.depth = self.depth - 1
  if not ok then error(err, 2) end
  return true
end

function PlayersSvc.new()
  return setmetatable({
    PlayerAdded = Signal.new(), PlayerRemoving = Signal.new(), _players = {},
    names = {}, name_failures = 0, on_name_lookup = nil, name_calls = {},
  }, PlayersSvc)
end

function PlayersSvc:GetPlayerByUserId(user_id)
  for i = 1, #self._players do
    local p = self._players[i]
    if tostring(p.UserId) == tostring(user_id) then return p end
  end
  return nil
end

function PlayersSvc:GetNameFromUserIdAsync(user_id)
  local key = tostring(user_id)
  self.name_calls[#self.name_calls + 1] = key
  if self.on_name_lookup ~= nil then self.on_name_lookup(key) end
  if self.name_failures > 0 then
    self.name_failures = self.name_failures - 1
    error("simulated_name_lookup_error", 0)
  end
  return self.names[key]
end

function PlayersSvc:GetPlayers()
  local list = {}
  for i = 1, #self._players do list[i] = self._players[i] end
  return list
end

function PlayersSvc:add_online(player)
  self._players[#self._players + 1] = player
  return player
end

function PlayersSvc:add_player(player)
  self:add_online(player)
  self.PlayerAdded:Fire(player)
  return player
end

function PlayersSvc:remove_player(player)
  for i = 1, #self._players do
    if self._players[i] == player then
      table.remove(self._players, i)
      break
    end
  end
  self.PlayerRemoving:Fire(player)
end

function FakeServices.new_enums() return { CurrencyType = { GALLERY = 0, GOLD = 1 } } end

FakeServices.Signal, FakeServices.DataStore = Signal, DataStore
FakeServices.DataStoreService, FakeServices.CommodityService = DataStoreSvc, CommoditySvc
FakeServices.TaskService, FakeServices.PlayersService = TaskSvc, PlayersSvc
FakeServices.ArchiveService, FakeServices.RankService = ArchiveSvc, RankSvc

return FakeServices
