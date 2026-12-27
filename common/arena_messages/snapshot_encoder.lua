-- 快照流式线格式编码器：复用输出缓冲与行记录，按快照 schema 字段序写出 JSON，不创建逐实体临时表/字符串。
local constants = require("common.arena_messages.constants")
local messages = require("common.arena_messages.messages")

local M = {}

local SNAPSHOT_SCHEMA = messages.MESSAGE_DEFINITIONS[messages.MESSAGE_TYPES.SNAPSHOT].schema
local SNAKE_SCHEMA = assert(SNAPSHOT_SCHEMA.defs.snakes.spec.items)
local PICKUP_SCHEMA = assert(SNAPSHOT_SCHEMA.defs.pickups.spec.items)
local PLACED_SCHEMA = assert(SNAPSHOT_SCHEMA.defs.placed.spec.items)
local PROJECTILE_SCHEMA = assert(SNAPSHOT_SCHEMA.defs.projectiles.spec.items)
local EFFECT_SCHEMA = assert(SNAPSHOT_SCHEMA.defs.effects.spec.items)
local LOCAL_PLAYER_SCHEMA = assert(SNAPSHOT_SCHEMA.defs.local_player.spec)

local SNAPSHOT_FIELD_ORDER = SNAPSHOT_SCHEMA.order
if #SNAPSHOT_FIELD_ORDER ~= 7
  or SNAPSHOT_FIELD_ORDER[1] ~= "tick"
  or SNAPSHOT_FIELD_ORDER[2] ~= "snakes"
  or SNAPSHOT_FIELD_ORDER[3] ~= "pickups"
  or SNAPSHOT_FIELD_ORDER[4] ~= "placed"
  or SNAPSHOT_FIELD_ORDER[5] ~= "projectiles"
  or SNAPSHOT_FIELD_ORDER[6] ~= "effects"
  or SNAPSHOT_FIELD_ORDER[7] ~= "local_player"
then
  error("快照流式编码器要求固定字段顺序")
end

local NEXT_KEY_TOKENS = {}
local FIRST_KEY_TOKENS = {}
local PACKED_VALUE_TOKENS = {}

local function collect_keys(spec)
  if spec == nil or type(spec) ~= "table" then
    return
  end
  local kind = spec.type
  if kind == "object" then
    local order = spec.order
    for i = 1, #order do
      local name = order[i]
      if NEXT_KEY_TOKENS[name] == nil then
        local token = '"' .. name .. '":'
        NEXT_KEY_TOKENS[name] = "," .. token
        FIRST_KEY_TOKENS[name] = "{" .. token
      end
      local field = spec.defs[name]
      local child = field.spec
      if child.type == "enum" then
        local tokens = {}
        for item in pairs(child.set) do
          if item:match("^[%w_]+$") then
            tokens[item] = NEXT_KEY_TOKENS[name] .. '"' .. item .. '"'
          end
        end
        PACKED_VALUE_TOKENS[field] = tokens
      elseif child.type == "int" then
        PACKED_VALUE_TOKENS[field] = { [0] = NEXT_KEY_TOKENS[name] .. "0" }
      elseif child.type == "bool" then
        PACKED_VALUE_TOKENS[field] = {
          [false] = NEXT_KEY_TOKENS[name] .. "false",
          [true] = NEXT_KEY_TOKENS[name] .. "true",
        }
      end
      collect_keys(child)
    end
  elseif kind == "array" then
    collect_keys(spec.items)
  elseif kind == "variant" then
    for _, variant in pairs(spec.variants) do
      collect_keys(variant)
    end
  end
end
collect_keys(SNAPSHOT_SCHEMA)

---@type string[]
local DIGIT_CHARS = { "0", "1", "2", "3", "4", "5", "6", "7", "8", "9" }
---@type string[]
local DIGIT_BUFFER = {}
for i = 1, 32 do
  DIGIT_BUFFER[i] = "0"
end
---@type integer[]
local FRACTION_BUFFER = {}
for i = 1, 12 do
  FRACTION_BUFFER[i] = 0
end
local ESCAPE_OUT = {
  ['"'] = '\\"',
  ["\\"] = "\\\\",
  ["\b"] = "\\b",
  ["\f"] = "\\f",
  ["\n"] = "\\n",
  ["\r"] = "\\r",
  ["\t"] = "\\t",
}
---@type table<integer, string>
local ESCAPE_BYTES = {}
for b = 0, 31 do
  local hex = string.format("%02x", b)
  ESCAPE_BYTES[b] = "\\u00" .. hex
end

local QUOTE = '"'
local COMMA = ","
local LBRACE = "{"
local RBRACE = "}"
local LBRACKET = "["
local RBRACKET = "]"
local TRUE_TOKEN = "true"
local FALSE_TOKEN = "false"
local MINUS_TOKEN = "-"
local DOT_TOKEN = "."
local ENVELOPE_PREFIX = '{"version":'
local ENVELOPE_MIDDLE = ',"channel":"snake:snapshot","type":"snapshot","seq":'
local TICK_PREFIX = ',"tick":'
local LOCAL_PLAYER_PREFIX = ',"local_player":'

---@type number[]
local SCALES = {}
local scale = 1
for i = 0, 12 do
  SCALES[i] = scale
  scale = scale * 10
end

local ZERO_TOKEN = "0"
---@type table<integer, string>
local SMALL_INT_TOKENS = {}
---@type table<integer, string>
local FIXED_3_FRACTION_TOKENS = {}
---@type table<string, table<boolean, string[]>>
local COORDINATE_TOKENS = {}

---@param enc SnapshotEncoder
---@param token string
local function push(enc, token)
  local count = enc.count + 1
  enc.count = count
  enc.out[count] = token
end

---@param enc SnapshotEncoder
---@param value integer
local function write_uint(enc, value)
  if value < 0 then
    push(enc, MINUS_TOKEN)
    value = -value
  end
  local token = SMALL_INT_TOKENS[value]
  if token ~= nil then
    push(enc, token)
    return
  end
  local digits = 0
  while value > 0 do
    digits = digits + 1
    DIGIT_BUFFER[digits] = assert(DIGIT_CHARS[(value % 10) + 1])
    value = value // 10
  end
  for i = digits, 1, -1 do
    push(enc, DIGIT_BUFFER[i])
  end
end

---@param enc SnapshotEncoder
---@param value number
---@param decimals integer
---@param key string?
local function write_fixed(enc, value, decimals, key)
  if value ~= value or value == math.huge or value == -math.huge then
    value = 0
  end
  local scale_value = assert(math.tointeger(SCALES[decimals]))
  local negative = value < 0
  if negative then
    value = -value
  end
  local scaled = assert(math.tointeger(math.floor(value * scale_value + 0.5)))
  if scaled == 0 then
    negative = false
  end
  local integer_part = scaled // scale_value
  local fraction = scaled % scale_value
  local tokens = COORDINATE_TOKENS[key]
  local token = tokens and tokens[negative][integer_part]
  if token then
    push(enc, token)
  else
    if key then
      push(enc, key)
    end
    if negative then
      push(enc, MINUS_TOKEN)
    end
    write_uint(enc, integer_part)
  end
  if fraction == 0 then
    return
  end
  if decimals == 3 then
    push(enc, FIXED_3_FRACTION_TOKENS[fraction])
    return
  end
  push(enc, DOT_TOKEN)
  for i = 1, decimals do
    FRACTION_BUFFER[i] = fraction % 10
    fraction = fraction // 10
  end
  local zero_suffix = 0
  while zero_suffix < decimals and FRACTION_BUFFER[zero_suffix + 1] == 0 do
    zero_suffix = zero_suffix + 1
  end
  for i = decimals, zero_suffix + 1, -1 do
    push(enc, assert(DIGIT_CHARS[FRACTION_BUFFER[i] + 1]))
  end
end

---@param enc SnapshotEncoder
---@param value string
local function write_string(enc, value)
  local length = #value
  local needs_escape = false
  for i = 1, length do
    local b = value:byte(i)
    if b == 34 or b == 92 or b < 32 then
      needs_escape = true
      break
    end
  end
  push(enc, QUOTE)
  if not needs_escape then
    push(enc, value)
  else
    local start = 1
    for i = 1, length do
      local b = value:byte(i)
      if b == 34 or b == 92 or b < 32 then
        if i > start then
          push(enc, value:sub(start, i - 1))
        end
        local ch = value:sub(i, i)
        push(enc, ESCAPE_OUT[ch] or ESCAPE_BYTES[b])
        start = i + 1
      end
    end
    if start <= length then
      push(enc, value:sub(start))
    end
  end
  push(enc, QUOTE)
end

---@param enc SnapshotEncoder
---@param spec table
---@param value any
---@param key string?
local function serialize_value(enc, spec, value, key)
  local kind = spec.type
  if kind == "number" or kind == "angle" then
    write_fixed(enc, value, enc.decimals, key)
    return
  end
  if key then
    push(enc, key)
  end
  if kind == "int" then
    write_uint(enc, value)
  elseif kind == "bool" then
    push(enc, value and TRUE_TOKEN or FALSE_TOKEN)
  elseif kind == "string" or kind == "enum" then
    write_string(enc, value)
  elseif kind == "array" then
    push(enc, LBRACKET)
    local items = spec.items
    local count = #value
    for i = 1, count do
      if i > 1 then
        push(enc, COMMA)
      end
      serialize_value(enc, items, value[i])
    end
    push(enc, RBRACKET)
  elseif kind == "object" or kind == "variant" then
    if kind == "variant" then
      spec = spec.variants[value[spec.discriminator]]
    end
    local order = spec.order
    local keys = FIRST_KEY_TOKENS
    for i = 1, #order do
      local name = order[i]
      local field_value = value[name]
      if field_value ~= nil then
        local field = spec.defs[name]
        local value_tokens = PACKED_VALUE_TOKENS[field]
        local packed_token = value_tokens and keys == NEXT_KEY_TOKENS and value_tokens[field_value]
        if packed_token then
          push(enc, packed_token)
        else
          serialize_value(enc, field.spec, field_value, keys[name])
        end
        keys = NEXT_KEY_TOKENS
      end
    end
    if keys == FIRST_KEY_TOKENS then
      push(enc, LBRACE)
    end
    push(enc, RBRACE)
  end
end

---@class SnapshotRowCache
---@field entity_ids integer[]
---@field starts integer[]
---@field ends integer[]
---@field batch_ids integer[]

---@return SnapshotRowCache
local function new_row_cache()
  return {
    entity_ids = {},
    starts = {},
    ends = {},
    batch_ids = {},
  }
end

---@param enc SnapshotEncoder
---@param key string
---@param cache SnapshotRowCache
local function begin_rows(enc, key, cache)
  push(enc, key)
  push(enc, LBRACKET)
  enc.current_cache = enc.batch_source and cache
  enc.first_row = true
end

---@param enc SnapshotEncoder
---@param spec table
---@param row table
---@param slot_index integer?
local function add_common_row(enc, spec, row, slot_index)
  if enc.first_row then
    enc.first_row = false
  else
    push(enc, COMMA)
  end
  local output_first = enc.count + 1
  serialize_value(enc, spec, row)
  local cache = enc.current_cache
  if not cache or not slot_index or cache.batch_ids[slot_index] == enc.batch_id then
    return
  end
  local memo_first = enc.memo_size + 1
  local row_length = enc.count - output_first + 1
  enc.memo[memo_first] = COMMA
  table.move(enc.out, output_first, enc.count, memo_first + 1, enc.memo)
  enc.memo_size = memo_first + row_length
  cache.starts[slot_index] = memo_first
  cache.ends[slot_index] = enc.memo_size
  cache.entity_ids[slot_index] = row.entity_id
  cache.batch_ids[slot_index] = enc.batch_id
end

local function new_item_row()
  return {
    level = 0,
    max_level = 1,
    price_gold_beans = 0,
    at_max_level = false,
  }
end

local function new_local_player_row()
  local shop = {}
  for _, key in pairs(messages.UPGRADES) do
    shop[key] = new_item_row()
  end
  local revive = {
    remaining_ticks = 0,
    total_ticks = 0,
    death_x_m = 0,
    death_y_m = 0,
    available_modes = {},
  }
  local row = {
    upgrades = {},
    shop = shop,
    revive = revive,
    revive_backing = revive,
  }
  return row
end

---@class SnapshotEncoder
---@field out string[]
---@field count integer
---@field decimals integer
---@field snake_row table
---@field snake_segment_pool table[]
---@field pickup_row table
---@field placed_row table
---@field projectile_row table
---@field effect_row table
---@field local_player_row table
---@field local_mode_count integer
---@field memo string[]
---@field memo_size integer
---@field batch_source table?
---@field batch_tick integer?
---@field batch_decimals integer?
---@field batch_id integer
---@field current_cache SnapshotRowCache?
---@field first_row boolean
---@field snake_cache SnapshotRowCache
---@field pickup_cache SnapshotRowCache
---@field placed_cache SnapshotRowCache
---@field projectile_cache SnapshotRowCache
---@field effect_cache SnapshotRowCache
local Encoder = {}
Encoder.__index = Encoder

---@return SnapshotEncoder
function M.new()
  if SMALL_INT_TOKENS[0] == nil then
    SMALL_INT_TOKENS[0] = ZERO_TOKEN
    for i = 1, 999 do
      SMALL_INT_TOKENS[i] = tostring(i)
      FIXED_3_FRACTION_TOKENS[i] = string.format(".%03d", i):gsub("0+$", "")
    end
    for _, key in ipairs({ FIRST_KEY_TOKENS.x_m, NEXT_KEY_TOKENS.x_m, NEXT_KEY_TOKENS.y_m }) do
      local positive = {}
      local negative = {}
      for i = 0, constants.LIMITS.ARENA_HALF_EXTENT_M do
        local digits = SMALL_INT_TOKENS[i] or tostring(i)
        positive[i] = key .. digits
        negative[i] = key .. MINUS_TOKEN .. digits
      end
      COORDINATE_TOKENS[key] = { [false] = positive, [true] = negative }
    end
  end
  local snake_row = {
    segments = {},
    attributes = {},
    stat_pickup_counts = {},
    buffs = {},
  }
  return setmetatable({
    out = {},
    count = 0,
    decimals = constants.SNAPSHOT.POSITION_DECIMALS,
    snake_row = snake_row,
    snake_segment_pool = {},
    pickup_row = {},
    placed_row = {},
    projectile_row = {},
    effect_row = {},
    local_player_row = new_local_player_row(),
    local_mode_count = 0,
    memo = {},
    memo_size = 0,
    batch_id = 0,
    snake_cache = new_row_cache(),
    pickup_cache = new_row_cache(),
    placed_cache = new_row_cache(),
    projectile_cache = new_row_cache(),
    effect_cache = new_row_cache(),
  }, Encoder)
end

---@param seq integer
---@param tick integer
---@param snapshot_identity table? 同一模拟在同一拍内可共享公共行，省略时逐条编码
function Encoder:begin(seq, tick, snapshot_identity)
  if self.batch_source ~= snapshot_identity
    or self.batch_tick ~= tick
    or self.batch_decimals ~= self.decimals
  then
    self.batch_source = snapshot_identity
    self.batch_tick = tick
    self.batch_decimals = self.decimals
    self.batch_id = self.batch_id + 1
    self.memo_size = 0
  end
  self.count = 0
  push(self, ENVELOPE_PREFIX)
  write_uint(self, constants.VERSION)
  push(self, ENVELOPE_MIDDLE)
  write_uint(self, seq)
  push(self, TICK_PREFIX)
  write_uint(self, tick)
  begin_rows(self, NEXT_KEY_TOKENS.snakes, self.snake_cache)
end

---@param slot_index integer
---@param entity_id integer
---@return boolean 已将同一实体的缓存行写入当前快照
function Encoder:reuse_row(slot_index, entity_id)
  local cache = self.current_cache
  if not cache
    or cache.batch_ids[slot_index] ~= self.batch_id
    or cache.entity_ids[slot_index] ~= entity_id
  then
    return false
  end
  local first = assert(cache.starts[slot_index])
  local last = assert(cache.ends[slot_index])
  if self.first_row then
    first = first + 1
    self.first_row = false
  end
  table.move(self.memo, first, last, self.count + 1, self.out)
  self.count = self.count + last - first + 1
  return true
end

---@param slot_index integer?
function Encoder:add_snake(slot_index)
  add_common_row(self, SNAKE_SCHEMA, self.snake_row, slot_index)
end

function Encoder:end_snakes()
  push(self, RBRACKET)
  begin_rows(self, NEXT_KEY_TOKENS.pickups, self.pickup_cache)
end

---@param slot_index integer?
function Encoder:add_pickup(slot_index)
  add_common_row(self, PICKUP_SCHEMA, self.pickup_row, slot_index)
end

function Encoder:end_pickups()
  push(self, RBRACKET)
  begin_rows(self, NEXT_KEY_TOKENS.placed, self.placed_cache)
end

---@param slot_index integer?
function Encoder:add_placed(slot_index)
  add_common_row(self, PLACED_SCHEMA, self.placed_row, slot_index)
end

function Encoder:end_placed()
  push(self, RBRACKET)
  begin_rows(self, NEXT_KEY_TOKENS.projectiles, self.projectile_cache)
end

---@param slot_index integer?
function Encoder:add_projectile(slot_index)
  add_common_row(self, PROJECTILE_SCHEMA, self.projectile_row, slot_index)
end

function Encoder:end_projectiles()
  push(self, RBRACKET)
  begin_rows(self, NEXT_KEY_TOKENS.effects, self.effect_cache)
end

---@param slot_index integer?
function Encoder:add_effect(slot_index)
  add_common_row(self, EFFECT_SCHEMA, self.effect_row, slot_index)
end

function Encoder:end_effects()
  push(self, RBRACKET)
  self.current_cache = nil
end

function Encoder:add_local_player()
  push(self, LOCAL_PLAYER_PREFIX)
  serialize_value(self, LOCAL_PLAYER_SCHEMA, self.local_player_row)
end

function Encoder:set_local_modes(modes, count)
  local destination = self.local_player_row.revive_backing.available_modes
  for i = count + 1, self.local_mode_count do
    destination[i] = nil
  end
  for i = 1, count do
    destination[i] = modes[i]
  end
  self.local_mode_count = count
end

function Encoder:finish()
  push(self, RBRACE)
  local wire = table.concat(self.out, "", 1, self.count)
  self.count = 0
  return wire
end

return M
