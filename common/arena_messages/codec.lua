-- 协议编解码器：加载期编译声明式模式，提供严格信封校验、确定性 JSON 序列化与零分配流式快照编码。
local definitions = require("common.arena_messages.definitions")
local wire = require("common.arena_messages.wire")

local M = {}
local ERRORS, LIMITS, TWO_PI = definitions.ERRORS, definitions.LIMITS, math.pi * 2
local RESERVED_KEYS = { version = true, channel = true, type = true, seq = true }
local PARSE_OPTS = { max_depth = LIMITS.MAX_JSON_DEPTH, max_items = LIMITS.MAX_JSON_ITEMS }

local function to_set(tbl)
  local set = {}
  for _, v in pairs(tbl) do set[v] = true end
  return set
end
local KNOWN_CHANNELS, KNOWN_ERRORS = to_set(definitions.CHANNELS), to_set(ERRORS)

local function packed_values(spec, key)
  if spec.type == "int" then return { [0] = key .. "0" } end
  if spec.type == "bool" then return { [false] = key .. "false", [true] = key .. "true" } end
  if spec.type == "enum" then
    local tokens = {}
    for item in pairs(spec.set) do
      if item:match("^[%w_]+$") then tokens[item] = key .. '"' .. item .. '"' end
    end
    return tokens
  end
end

local function compile(node)
  local kind = node.type
  if kind == "enum" then
    return { type = "enum", set = to_set(node.map) }
  elseif kind == "array" then
    return { type = "array", items = compile(node.items), min_items = node.min_items, max_items = node.max_items }
  elseif kind == "object" then
    local defs, order, allowed, fields = {}, {}, {}, node.fields
    for i = 1, #fields do
      local f = fields[i]
      local name, spec = f[1], compile(f[2])
      local key = '"' .. name .. '":'
      defs[name] = {
        name = name, spec = spec, optional = f[3] == true,
        first_key = "{" .. key, next_key = "," .. key, packed = packed_values(spec, "," .. key),
      }
      order[i], allowed[name] = name, true
    end
    return { type = "object", defs = defs, order = order, allowed = allowed }
  elseif kind == "variant" then
    local disc, variants = node.discriminator, {}
    for k, v in pairs(node.variants) do variants[k] = compile(v) end
    return { type = "variant", discriminator = disc, variants = variants }
  end
  return node
end

local COMPILED_DEFS = {}
for msg_type, def in pairs(definitions.MESSAGE_DEFINITIONS) do
  COMPILED_DEFS[msg_type] = { channel = def.channel, schema = compile(def.schema), requires_request_id = def.requires_request_id }
end
local SNAPSHOT_SCHEMA = COMPILED_DEFS[definitions.MESSAGE_TYPES.SNAPSHOT].schema
local SD = SNAPSHOT_SCHEMA.defs
local SNAKE_SCHEMA, PICKUP_SCHEMA = assert(SD.snakes.spec.items), assert(SD.pickups.spec.items)
local PLACED_SCHEMA, PROJECTILE_SCHEMA = assert(SD.placed.spec.items), assert(SD.projectiles.spec.items)
local EFFECT_SCHEMA, LOCAL_PLAYER_SCHEMA = assert(SD.effects.spec.items), assert(SD.local_player.spec)
if table.concat(SNAPSHOT_SCHEMA.order, ",") ~= "tick,snakes,pickups,placed,projectiles,effects,local_player" then
  error("快照流式编码器要求固定字段顺序")
end

---@type string[]
local DIGIT_CHARS = { "0", "1", "2", "3", "4", "5", "6", "7", "8", "9" }
---@type string[]
local DIGIT_BUFFER = {}
---@type integer[]
local FRACTION_BUFFER = {}
---@type table<integer, string>
local ESCAPE_BYTES = {}
---@type table<integer, integer>
local SCALES = {
  [0] = 1, 10, 100, 1000, 10000, 100000, 1000000, 10000000,
  100000000, 1000000000, 10000000000, 100000000000, 1000000000000,
}
for i = 1, 32 do DIGIT_BUFFER[i] = "0" end
for i = 1, 12 do FRACTION_BUFFER[i] = 0 end
for b = 0, 31 do ESCAPE_BYTES[b] = "\\u00" .. string.format("%02x", b) end
local ESCAPE_OUT = wire.ESCAPE_OUT
---@type table<integer, string>
local SMALL_INT_TOKENS = { [0] = "0" }
---@type table<integer, string>
local FIXED_3_FRACTION_TOKENS = {}
---@type table<string, table<boolean, string[]>>
local COORDINATE_TOKENS = {}

local function prepare_snapshot_tokens()
  if SMALL_INT_TOKENS[1] then return end
  for i = 1, 999 do
    SMALL_INT_TOKENS[i] = tostring(i)
    FIXED_3_FRACTION_TOKENS[i] = string.format(".%03d", i):gsub("0+$", "")
  end
  local fields = SNAKE_SCHEMA.defs
  for _, key in ipairs({ fields.x_m.first_key, fields.x_m.next_key, fields.y_m.next_key }) do
    local positive, negative = {}, {}
    for i = 0, LIMITS.ARENA_HALF_EXTENT_M do
      local digits = SMALL_INT_TOKENS[i] or tostring(i)
      positive[i], negative[i] = key .. digits, key .. "-" .. digits
    end
    COORDINATE_TOKENS[key] = { [false] = positive, [true] = negative }
  end
end

local function push(enc, token)
  local count = enc.count + 1
  enc.count = count
  enc.out[count] = token
end

local function write_uint(enc, value)
  if value < 0 then
    push(enc, "-")
    value = -value
  end
  local token = SMALL_INT_TOKENS[value]
  if token then return push(enc, token) end
  local digits = 0
  while value > 0 do
    digits = digits + 1
    DIGIT_BUFFER[digits] = DIGIT_CHARS[(value % 10) + 1]
    value = value // 10
  end
  for i = digits, 1, -1 do push(enc, DIGIT_BUFFER[i]) end
end

local function write_fixed(enc, value, decimals, key)
  if not wire.is_finite_number(value) then value = 0 end
  local scale = SCALES[decimals]
  local scaled = assert(math.tointeger(math.floor(math.abs(value) * scale + 0.5)))
  local negative = value < 0 and scaled > 0
  local integer_part, fraction = scaled // scale, scaled % scale
  local tokens = COORDINATE_TOKENS[key]
  local token = tokens and tokens[negative][integer_part]
  if token then
    push(enc, token)
  else
    if key then push(enc, key) end
    if negative then push(enc, "-") end
    write_uint(enc, integer_part)
  end
  if fraction == 0 then return end
  if decimals == 3 then
    push(enc, FIXED_3_FRACTION_TOKENS[fraction])
  else
    push(enc, ".")
    local frac_len = decimals
    while fraction % 10 == 0 do fraction, frac_len = fraction // 10, frac_len - 1 end
    for i = 1, frac_len do
      FRACTION_BUFFER[i] = fraction % 10
      fraction = fraction // 10
    end
    for i = frac_len, 1, -1 do push(enc, DIGIT_CHARS[FRACTION_BUFFER[i] + 1]) end
  end
end

local function write_string(enc, value)
  push(enc, '"')
  local p = value:find('["\\\0-\31]')
  if not p then
    push(enc, value)
  else
    local start, len = 1, #value
    while p do
      if p > start then push(enc, value:sub(start, p - 1)) end
      push(enc, ESCAPE_OUT[value:sub(p, p)] or ESCAPE_BYTES[value:byte(p)])
      start = p + 1
      p = value:find('["\\\0-\31]', start)
    end
    if start <= len then push(enc, value:sub(start)) end
  end
  push(enc, '"')
end

-- 统一序列化器：enc.decimals 非空时按流式快照定点数与原序写出（零分配），为空时按通用浮点与判别键置顶写出。
local function serialize_value(enc, spec, value, key)
  local kind = spec.type
  if enc.decimals and (kind == "number" or kind == "angle") then
    return write_fixed(enc, value, enc.decimals, key)
  end
  if key then push(enc, key) end
  if kind == "int" then
    write_uint(enc, value)
  elseif kind == "number" or kind == "angle" then
    push(enc, wire.format_number(value))
  elseif kind == "bool" then
    push(enc, value and "true" or "false")
  elseif kind == "string" or kind == "enum" then
    write_string(enc, value)
  elseif kind == "array" then
    push(enc, "[")
    for i = 1, #value do
      if i > 1 then push(enc, ",") end
      serialize_value(enc, spec.items, value[i])
    end
    push(enc, "]")
  elseif kind == "object" or kind == "variant" then
    local disc_name = nil
    if kind == "variant" then
      local dn = spec.discriminator
      spec = spec.variants[value[dn]]
      if not enc.decimals then disc_name = dn end
    end
    local first = true
    if disc_name then
      push(enc, spec.defs[disc_name].first_key)
      write_string(enc, value[disc_name])
      first = false
    end
    for i = 1, #spec.order do
      local name = spec.order[i]
      local fv = value[name]
      if name ~= disc_name and fv ~= nil then
        local field = spec.defs[name]
        local packed = not first and field.packed and field.packed[fv]
        if packed then
          push(enc, packed)
        else
          serialize_value(enc, field.spec, fv, first and field.first_key or field.next_key)
        end
        first = false
      end
    end
    if first then push(enc, "{") end
    push(enc, "}")
  end
end

---@return never
local function abort(code) error(code, 0) end

local function assert_table(value, from_wire, expected_mt)
  if type(value) ~= "table" or value == wire.null then abort(ERRORS.INVALID_FIELD) end
  if from_wire and getmetatable(value) ~= expected_mt then abort(ERRORS.INVALID_FIELD) end
end

---@type fun(spec: table, value: any, from_wire: boolean, max_depth: integer, depth: integer, ignore_keys: table?): any
local validate_value

validate_value = function(spec, value, from_wire, max_depth, depth, ignore_keys)
  if depth > max_depth then abort(ERRORS.INVALID_FIELD) end
  local kind = spec.type
  if kind == "int" or kind == "number" or kind == "angle" then
    if type(value) ~= "number" or not wire.is_finite_number(value) then abort(ERRORS.INVALID_FIELD) end
    if kind == "angle" then
      local norm = value % TWO_PI
      return norm > math.pi and (norm - TWO_PI) or norm
    end
    if kind == "int" then
      value = math.tointeger(value)
      if not value then abort(ERRORS.INVALID_FIELD) end
    end
    if spec.min and value < spec.min then
      if not spec.clamp then abort(ERRORS.INVALID_FIELD) end
      value = spec.min
    end
    if spec.max and value > spec.max then
      if not spec.clamp then abort(ERRORS.INVALID_FIELD) end
      value = spec.max
    end
    return value
  elseif kind == "bool" then
    if type(value) ~= "boolean" then abort(ERRORS.INVALID_FIELD) end
    return value
  elseif kind == "string" or kind == "enum" then
    if type(value) ~= "string" or value:find("\0", 1, true) then abort(ERRORS.INVALID_FIELD) end
    if kind == "enum" then
      if not spec.set[value] then abort(ERRORS.INVALID_FIELD) end
      return value
    end
    local len = #value
    if (spec.min_len and len < spec.min_len) or (spec.max_len and len > spec.max_len)
      or (spec.pattern and not value:match(spec.pattern))
    then
      abort(ERRORS.INVALID_FIELD)
    end
    return value
  elseif kind == "array" then
    assert_table(value, from_wire, wire.array_mt)
    local count = 0
    for key in pairs(value) do
      if math.type(key) ~= "integer" or key < 1 then abort(ERRORS.INVALID_FIELD) end
      if key > count then count = key end
    end
    if count < spec.min_items or count > spec.max_items then abort(ERRORS.INVALID_FIELD) end
    -- wire.parse 每次解码产出独占新表：from_wire 时剥离元表并就地归一化，消除二次深拷贝分配。
    local out = from_wire and value or {}
    if from_wire then setmetatable(out, nil) end
    for i = 1, count do
      if value[i] == nil or value[i] == wire.null then abort(ERRORS.INVALID_FIELD) end
      out[i] = validate_value(spec.items, value[i], from_wire, max_depth, depth + 1, nil)
    end
    return out
  elseif kind == "object" then
    assert_table(value, from_wire, wire.object_mt)
    for key in pairs(value) do
      if type(key) ~= "string" or (not spec.allowed[key] and not (ignore_keys and ignore_keys[key])) then
        abort(ERRORS.UNKNOWN_FIELD)
      end
    end
    local out = from_wire and value or {}
    if from_wire then setmetatable(out, nil) end
    for i = 1, #spec.order do
      local name = spec.order[i]
      local f, fv = spec.defs[name], value[name]
      if fv == nil then
        if not f.optional then abort(ERRORS.MISSING_FIELD) end
      elseif fv == wire.null then
        abort(ERRORS.INVALID_FIELD)
      else
        out[name] = validate_value(f.spec, fv, from_wire, max_depth, depth + 1, nil)
      end
    end
    return out
  elseif kind == "variant" then
    assert_table(value, from_wire, wire.object_mt)
    local disc = value[spec.discriminator]
    if disc == nil then abort(ERRORS.MISSING_FIELD) end
    local variant = type(disc) == "string" and spec.variants[disc] or nil
    if not variant then abort(ERRORS.INVALID_FIELD) end
    return validate_value(variant, value, from_wire, max_depth, depth, ignore_keys)
  end
  abort(ERRORS.INVALID_FIELD)
end

local function check_version_err(version)
  if version == nil then return ERRORS.MISSING_FIELD end
  if type(version) ~= "number" or not math.tointeger(version) then return ERRORS.INVALID_FIELD end
  return version ~= definitions.VERSION and ERRORS.VERSION_MISMATCH or nil
end

local function require_str(value)
  if value == nil then abort(ERRORS.MISSING_FIELD) end
  if type(value) ~= "string" then abort(ERRORS.INVALID_FIELD) end
  return value
end

local function read_envelope_and_payload(raw, from_wire)
  local ver_err = check_version_err(raw.version)
  if ver_err then abort(ver_err) end
  local channel = require_str(raw.channel)
  if not KNOWN_CHANNELS[channel] then abort(ERRORS.UNKNOWN_CHANNEL) end
  local msg_type = require_str(raw.type)
  local def = COMPILED_DEFS[msg_type]
  if not def then abort(ERRORS.UNKNOWN_TYPE) end
  if def.channel ~= channel then abort(ERRORS.CHANNEL_MISMATCH) end
  local seq = raw.seq
  if seq == nil then abort(ERRORS.MISSING_FIELD) end
  local seq_int = type(seq) == "number" and math.tointeger(seq) or nil
  if not seq_int or seq_int < 0 or seq_int > LIMITS.MAX_SEQ then abort(ERRORS.INVALID_FIELD) end
  local spec = def.schema
  return definitions.VERSION, channel, msg_type, seq_int, spec,
    validate_value(spec, raw, from_wire, LIMITS.MAX_JSON_DEPTH, 0, RESERVED_KEYS)
end

local function normalize_message(raw, from_wire)
  local version, channel, msg_type, seq, spec, payload = read_envelope_and_payload(raw, from_wire)
  if from_wire then
    payload.version, payload.channel, payload.type, payload.seq = version, channel, msg_type, seq
    return payload
  end
  local message = { version = version, channel = channel, type = msg_type, seq = seq }
  for i = 1, #spec.order do
    local name = spec.order[i]
    if payload[name] ~= nil then message[name] = payload[name] end
  end
  return message
end

local function run_encode(message)
  if type(message) ~= "table" then abort(ERRORS.INVALID_PAYLOAD) end
  local version, channel, msg_type, seq, spec, payload = read_envelope_and_payload(message, false)
  local enc = {
    out = { '{"version":', tostring(version), ',"channel":', wire.escape_string(channel),
      ',"type":', wire.escape_string(msg_type), ',"seq":', tostring(seq) },
    count = 8,
  }
  for i = 1, #spec.order do
    local name = spec.order[i]
    local fv = payload[name]
    if fv ~= nil then
      local field = spec.defs[name]
      serialize_value(enc, field.spec, fv, field.next_key)
    end
  end
  push(enc, "}")
  local encoded = table.concat(enc.out, "", 1, enc.count)
  if #encoded > LIMITS.MAX_WIRE_BYTES then abort(ERRORS.MESSAGE_TOO_LARGE) end
  return encoded
end

local function run_decode(encoded)
  if type(encoded) ~= "string" or #encoded == 0 then abort(ERRORS.MALFORMED_WIRE) end
  if #encoded > LIMITS.MAX_WIRE_BYTES then abort(ERRORS.MESSAGE_TOO_LARGE) end
  local raw, parse_err = wire.parse(encoded, PARSE_OPTS)
  if not raw then abort(parse_err or ERRORS.MALFORMED_WIRE) end
  if getmetatable(raw) ~= wire.object_mt then abort(ERRORS.INVALID_PAYLOAD) end
  return normalize_message(raw, true)
end

local function guard(fn, fallback_err, arg1, arg2)
  local ok, result = pcall(fn, arg1, arg2)
  if not ok then
    return nil, (type(result) == "string" and KNOWN_ERRORS[result]) and result or fallback_err
  end
  return result
end

function M.encode(message) return guard(run_encode, ERRORS.INVALID_PAYLOAD, message) end
function M.decode(encoded) return guard(run_decode, ERRORS.MALFORMED_WIRE, encoded) end
function M.validate_message(message) return guard(normalize_message, ERRORS.INVALID_PAYLOAD, message, false) end

-- RemoteEvent 传输信封：固定 { version, wire } 单表负载，版本与 wire 类型都在共用协议层校验。
function M.wrap_wire(encoded_wire)
  if type(encoded_wire) ~= "string" then return nil, ERRORS.INVALID_PAYLOAD end
  return { version = definitions.VERSION, wire = encoded_wire }, nil
end

function M.unwrap_payload(payload)
  if type(payload) == "string" then return payload, nil end
  if type(payload) ~= "table" then return nil, ERRORS.INVALID_PAYLOAD end
  for key in pairs(payload) do
    if key ~= "version" and key ~= "wire" then return nil, ERRORS.UNKNOWN_FIELD end
  end
  local ver_err = check_version_err(payload.version)
  if ver_err then return nil, ver_err end
  if type(payload.wire) ~= "string" then return nil, ERRORS.INVALID_FIELD end
  return payload.wire, nil
end

function M.encode_envelope(message)
  local encoded, err = M.encode(message)
  return encoded ~= nil and M.wrap_wire(encoded) or nil, err
end

function M.decode_payload(payload)
  local encoded, err = M.unwrap_payload(payload)
  if encoded == nil then return nil, err end
  return M.decode(encoded)
end

---@class SnapshotRowCache
---@field entity_ids integer[]
---@field starts integer[]
---@field ends integer[]
---@field batch_ids integer[]

---@return SnapshotRowCache
local function new_row_cache()
  return { entity_ids = {}, starts = {}, ends = {}, batch_ids = {} }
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
---@field section_first boolean
---@field memo string[]
---@field memo_size integer
---@field batch_source table?
---@field batch_tick integer?
---@field batch_decimals integer?
---@field batch_id integer
---@field current_cache SnapshotRowCache?
---@field snake_cache SnapshotRowCache
---@field pickup_cache SnapshotRowCache
---@field placed_cache SnapshotRowCache
---@field projectile_cache SnapshotRowCache
---@field effect_cache SnapshotRowCache
local Encoder = {}
Encoder.__index = Encoder

local SnapshotEncoder = {}

---@return SnapshotEncoder
function SnapshotEncoder.new()
  prepare_snapshot_tokens()
  local shop = {}
  for _, key in pairs(definitions.UPGRADES) do
    shop[key] = { level = 0, max_level = 1, price_gold_beans = 0, at_max_level = false }
  end
  local revive = { remaining_ticks = 0, total_ticks = 0, death_x_m = 0, death_y_m = 0, available_modes = {} }
  return setmetatable({
    out = {}, count = 0, decimals = definitions.SNAPSHOT.POSITION_DECIMALS,
    snake_row = { segments = {}, attributes = {}, stat_pickup_counts = {}, buffs = {} },
    snake_segment_pool = {}, pickup_row = {}, placed_row = {}, projectile_row = {}, effect_row = {},
    local_player_row = { upgrades = {}, shop = shop, revive = revive, revive_backing = revive },
    local_mode_count = 0, section_first = true,
    memo = {}, memo_size = 0, batch_id = 0,
    snake_cache = new_row_cache(), pickup_cache = new_row_cache(), placed_cache = new_row_cache(),
    projectile_cache = new_row_cache(), effect_cache = new_row_cache(),
  }, Encoder)
end

local function write_item(enc, item_schema, row, slot_index)
  if enc.section_first then enc.section_first = false else push(enc, ",") end
  local first = enc.count + 1
  serialize_value(enc, item_schema, row)
  local cache = enc.current_cache
  if not cache or not slot_index or cache.batch_ids[slot_index] == enc.batch_id then return end
  local start = enc.memo_size + 1
  enc.memo[start] = ","
  table.move(enc.out, first, enc.count, start + 1, enc.memo)
  enc.memo_size = start + enc.count - first + 1
  cache.starts[slot_index], cache.ends[slot_index] = start, enc.memo_size
  cache.entity_ids[slot_index], cache.batch_ids[slot_index] = row.entity_id, enc.batch_id
end

local function begin_section(enc, token, cache)
  push(enc, token)
  enc.current_cache = enc.batch_source and cache
  enc.section_first = true
end

---@param snapshot_identity table? 同一模拟在同一拍内可共享公共行，省略时逐条编码
function Encoder:begin(seq, tick, snapshot_identity)
  if self.batch_source ~= snapshot_identity or self.batch_tick ~= tick or self.batch_decimals ~= self.decimals then
    self.batch_source, self.batch_tick, self.batch_decimals = snapshot_identity, tick, self.decimals
    self.batch_id = self.batch_id + 1
    self.memo_size = 0
  end
  self.count = 0
  push(self, '{"version":')
  write_uint(self, definitions.VERSION)
  push(self, ',"channel":"snake:snapshot","type":"snapshot","seq":')
  write_uint(self, seq)
  push(self, ',"tick":')
  write_uint(self, tick)
  begin_section(self, ',"snakes":[', self.snake_cache)
end

---@param slot_index integer
---@param entity_id integer
---@return boolean
function Encoder:reuse_row(slot_index, entity_id)
  local cache = self.current_cache
  if not cache or cache.batch_ids[slot_index] ~= self.batch_id or cache.entity_ids[slot_index] ~= entity_id then
    return false
  end
  local first = assert(cache.starts[slot_index])
  local last = assert(cache.ends[slot_index])
  if self.section_first then
    first = first + 1
    self.section_first = false
  end
  table.move(self.memo, first, last, self.count + 1, self.out)
  self.count = self.count + last - first + 1
  return true
end

function Encoder:add_snake(index) write_item(self, SNAKE_SCHEMA, self.snake_row, index) end
function Encoder:end_snakes() begin_section(self, '],"pickups":[', self.pickup_cache) end
function Encoder:add_pickup(index) write_item(self, PICKUP_SCHEMA, self.pickup_row, index) end
function Encoder:end_pickups() begin_section(self, '],"placed":[', self.placed_cache) end
function Encoder:add_placed(index) write_item(self, PLACED_SCHEMA, self.placed_row, index) end
function Encoder:end_placed() begin_section(self, '],"projectiles":[', self.projectile_cache) end
function Encoder:add_projectile(index) write_item(self, PROJECTILE_SCHEMA, self.projectile_row, index) end
function Encoder:end_projectiles() begin_section(self, '],"effects":[', self.effect_cache) end
function Encoder:add_effect(index) write_item(self, EFFECT_SCHEMA, self.effect_row, index) end
function Encoder:end_effects()
  push(self, "]")
  self.current_cache = nil
end
function Encoder:add_local_player()
  push(self, ',"local_player":')
  serialize_value(self, LOCAL_PLAYER_SCHEMA, self.local_player_row)
end
function Encoder:set_local_modes(modes, count)
  local destination = self.local_player_row.revive_backing.available_modes
  for i = count + 1, self.local_mode_count do destination[i] = nil end
  for i = 1, count do destination[i] = modes[i] end
  self.local_mode_count = count
end
function Encoder:finish()
  push(self, "}")
  local encoded = table.concat(self.out, "", 1, self.count)
  self.count = 0
  return encoded
end

M.SnapshotEncoder = SnapshotEncoder
return M
