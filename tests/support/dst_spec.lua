local Spec = { VERSION = 1, MAX_BYTES = 8 * 1024 * 1024, MAX_MS = 120000 }
local MAX_EVENTS = 1024

local function integer(value, minimum, maximum)
  return math.type(value) == "integer" and value >= minimum and value <= maximum
end

local function token(value)
  return type(value) == "string" and #value <= 64 and value:match("^[A-Za-z0-9_%.@%-]+$")
end

local function duration(value) return integer(value, 0, Spec.MAX_MS) end
local function product(value)
  return value == "SIZE" or value == "SPEED" or value == "keep_revive" or value == "paradise_coin"
end
local function outcome(value) return value == "OK" or value == "UNKNOWN" or value == "BEFORE" end
local function boolean(value) return type(value) == "boolean" end

local FIELDS = {
  SIZE = "number", SPEED = "number", panels = "number", writes = "number", receipts = "number",
  online = "boolean", ok = "boolean", reason = "string", receipt_id = "string",
  write_history = "string", orders = "string", retry = "string",
  lifetime = "number", deltas = "number", projection_writes = "number", ranked = "boolean",
  score = "number", board_retry = "boolean", board_version = "number", delta_published = "boolean",
  waiting = "boolean", same_entity = "boolean", session_revives = "number", review = "string",
  revive_receipts = "number", revive_result = "string",
}

local EVENTS = {
  buy = { product = product, request_id = token, delay_ms = duration, drop = boolean },
  pay = { product = product, delay_ms = duration },
  store = { outcome = outcome, pause_ms = duration },
  fail_projection = { attempts = function(value) return integer(value, 1, MAX_EVENTS) end },
  retry_board = {},
  expect = { id = token, field = function(field) return FIELDS[field] end, value = function() return true end },
  observe = {}, disconnect = {}, reconnect = {}, retry_purchase = {}, mark_entity = {}, kill = {},
}

local function validate_event(event, ids)
  local rules = assert(EVENTS[event.op], "未知事件")
  assert(duration(event.at_ms), "非法事件时间")
  for key, value in pairs(event) do
    if key ~= "at_ms" and key ~= "op" then
      assert(rules[key] and rules[key](value), "非法事件字段: " .. tostring(key))
    end
  end
  if rules.product then assert(event.product, "缺少商品") end
  if rules.outcome then assert(event.outcome, "缺少写入结果") end
  if rules.attempts then assert(event.attempts, "缺少失败次数") end
  if event.op == "expect" then
    assert(event.id and not ids[event.id], "断言标识缺失或重复")
    ids[event.id] = true
    assert(FIELDS[event.field] == type(event.value), "非法断言字段或期望值")
  end
end

local function array(values, minimum, maximum)
  assert(type(values) == "table" and integer(#values, minimum, maximum), "数组长度越界")
  local count = 0
  for key in pairs(values) do
    assert(integer(key, 1, #values), "需要连续数组")
    count = count + 1
  end
  assert(count == #values, "需要连续数组")
end

function Spec.validate(spec)
  assert(spec.version == nil or spec.version == Spec.VERSION, "不支持的调度轨迹版本")
  assert(integer(spec.seed, 0, 0xffffffff), "非法种子")
  local initial = spec.initial
  assert(token(initial.account_id) and integer(initial.revives, 0, 1000000), "非法初始档案")
  for key in pairs(initial) do assert(key == "account_id" or key == "revives", "未知初始字段") end
  array(spec.events, 1, MAX_EVENTS)
  local ids = {}
  for _, event in ipairs(spec.events) do validate_event(event, ids) end
  if spec.choices ~= nil then
    array(spec.choices, 0, MAX_EVENTS * 3)
    for _, choice in ipairs(spec.choices) do assert(integer(choice, 1, MAX_EVENTS), "非法调度选择") end
  end
end

return Spec
