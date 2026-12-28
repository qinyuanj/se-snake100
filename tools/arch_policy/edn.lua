-- 纯 Lua 受限 EDN 解析与语义规范化工具：服务于 levels.edn 读取、policy.edn 防漂移与 uml-viewer IR 对账。
local M = {}

local function fail(source, line, msg)
  error(string.format("%s (line %d): %s", source or "<edn>", line, msg), 0)
end

local function new_reader(text, source)
  local norm = tostring(text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  return { src = norm, pos = 1, len = #norm, line = 1, source = source or "<edn>" }
end

local function skip_ws(r)
  local s, p, n = r.src, r.pos, r.len
  while p <= n do
    local b = s:byte(p)
    if b == 32 or b == 9 or b == 44 then
      p = p + 1
    elseif b == 10 then
      r.line = r.line + 1
      p = p + 1
    elseif b == 59 then
      local nl = s:find("\n", p + 1, true)
      if nl then
        r.line = r.line + 1
        p = nl + 1
      else
        p = n + 1
      end
    else
      break
    end
  end
  r.pos = p
end

local function peek(r)
  skip_ws(r)
  if r.pos > r.len then return nil end
  return r.src:sub(r.pos, r.pos)
end

local function read_string_raw(r)
  local start_line = r.line
  local s, p, n = r.src, r.pos + 1, r.len
  local out = {}
  while p <= n do
    local ch = s:sub(p, p)
    if ch == '"' then
      local raw = s:sub(r.pos, p)
      r.pos = p + 1
      return table.concat(out), raw
    elseif ch == "\\" then
      local nxt = s:sub(p + 1, p + 1)
      if nxt == "" then fail(r.source, start_line, "unterminated string escape") end
      if nxt == "n" then out[#out + 1] = "\n"
      elseif nxt == "r" then out[#out + 1] = "\r"
      elseif nxt == "t" then out[#out + 1] = "\t"
      elseif nxt == '"' or nxt == "\\" then out[#out + 1] = nxt
      else out[#out + 1] = nxt end
      p = p + 2
    else
      if ch == "\n" then r.line = r.line + 1 end
      out[#out + 1] = ch
      p = p + 1
    end
  end
  fail(r.source, start_line, "unterminated string literal")
end

local function is_delim(ch)
  return ch == "" or ch == " " or ch == "\t" or ch == "\n" or ch == ","
    or ch == ";" or ch == "[" or ch == "]" or ch == "{" or ch == "}"
    or ch == "(" or ch == ")" or ch == '"'
end

local function read_atom_raw(r)
  local s, p, n = r.src, r.pos, r.len
  local q = p
  while q <= n and not is_delim(s:sub(q, q)) do q = q + 1 end
  local raw = s:sub(p, q - 1)
  r.pos = q
  return raw
end

-- 将单个 EDN 表单转为语义规范化文本：支持嵌套 map 键序无关比对并拒绝重复键。
local function canonical_form(r)
  skip_ws(r)
  local ch = peek(r)
  if not ch then fail(r.source, r.line, "unexpected end of input") end
  local start_line = r.line

  if ch == '"' then
    local _, raw = read_string_raw(r)
    return raw
  elseif ch == "[" or ch == "(" then
    local close_ch = ch == "[" and "]" or ")"
    r.pos = r.pos + 1
    local items = {}
    while true do
      local nxt = peek(r)
      if not nxt then fail(r.source, start_line, "unterminated " .. ch .. close_ch) end
      if nxt == close_ch then
        r.pos = r.pos + 1
        return ch .. table.concat(items, " ") .. close_ch
      end
      items[#items + 1] = canonical_form(r)
    end
  elseif ch == "#" and r.src:sub(r.pos, r.pos + 1) == "#{" then
    r.pos = r.pos + 2
    local items = {}
    while true do
      local nxt = peek(r)
      if not nxt then fail(r.source, start_line, "unterminated #{}") end
      if nxt == "}" then
        r.pos = r.pos + 1
        table.sort(items)
        return "#{" .. table.concat(items, " ") .. "}"
      end
      items[#items + 1] = canonical_form(r)
    end
  elseif ch == "{" then
    r.pos = r.pos + 1
    local pairs_list, seen = {}, {}
    while true do
      local nxt = peek(r)
      if not nxt then fail(r.source, start_line, "unterminated map") end
      if nxt == "}" then
        r.pos = r.pos + 1
        table.sort(pairs_list, function(a, b) return a.k < b.k end)
        local flat = {}
        for _, pair in ipairs(pairs_list) do
          flat[#flat + 1] = pair.k .. " " .. pair.v
        end
        return "{" .. table.concat(flat, " ") .. "}"
      end
      local k_line = r.line
      local k = canonical_form(r)
      if seen[k] then fail(r.source, k_line, "duplicate map key " .. k) end
      seen[k] = true
      local v = canonical_form(r)
      pairs_list[#pairs_list + 1] = { k = k, v = v }
    end
  elseif ch == "]" or ch == "}" or ch == ")" then
    fail(r.source, start_line, "unexpected closing delimiter " .. ch)
  else
    return read_atom_raw(r)
  end
end

-- 解析顶层 map 为 { [":key"] = canonical_value_string }，拒绝重复键与非 keyword 键。
function M.canonicalize_top_level(text, source)
  local r = new_reader(text, source)
  if peek(r) ~= "{" then fail(r.source, r.line, "expected top-level map '{'") end
  r.pos = r.pos + 1
  local map, order = {}, {}
  while true do
    local ch = peek(r)
    if not ch then fail(r.source, r.line, "unterminated top-level map") end
    if ch == "}" then
      r.pos = r.pos + 1
      break
    end
    local k_line = r.line
    local key = canonical_form(r)
    if key:sub(1, 1) ~= ":" then fail(r.source, k_line, "expected keyword key, got " .. key) end
    if map[key] ~= nil then fail(r.source, k_line, "duplicate top-level key " .. key) end
    map[key] = canonical_form(r)
    order[#order + 1] = key
  end
  if peek(r) ~= nil then fail(r.source, r.line, "unexpected trailing content") end
  return map, order
end

-- 受限解析 levels.edn：只允许 {:levels [[:comp ...]]}，返回组数组与组件行号表。
function M.read_levels(text, source)
  local r = new_reader(text, source or "levels.edn")
  if peek(r) ~= "{" then fail(r.source, r.line, "expected top-level map '{'") end
  r.pos = r.pos + 1

  local groups, lines = nil, {}
  while true do
    local ch = peek(r)
    if not ch then fail(r.source, r.line, "unterminated top-level map") end
    if ch == "}" then
      r.pos = r.pos + 1
      break
    end
    local k_line = r.line
    local key = read_atom_raw(r)
    if key ~= ":levels" then fail(r.source, k_line, "unexpected top-level key " .. key) end
    if groups ~= nil then fail(r.source, k_line, "duplicate :levels key") end

    if peek(r) ~= "[" then fail(r.source, r.line, ":levels must be a vector") end
    r.pos = r.pos + 1
    groups = {}
    while true do
      local gch = peek(r)
      if not gch then fail(r.source, r.line, "unterminated :levels vector") end
      if gch == "]" then
        r.pos = r.pos + 1
        break
      end
      if gch ~= "[" then fail(r.source, r.line, "each level group must be a vector") end
      local g_line = r.line
      r.pos = r.pos + 1
      local group = {}
      while true do
        local ich = peek(r)
        if not ich then fail(r.source, g_line, "unterminated level group") end
        if ich == "]" then
          r.pos = r.pos + 1
          break
        end
        local item_line = r.line
        local tok = read_atom_raw(r)
        if tok:sub(1, 1) ~= ":" then fail(r.source, item_line, "level entry must be a keyword: " .. tok) end
        local name = tok:sub(2)
        if name:find("/", 1, true) then fail(r.source, item_line, "namespaced keyword forbidden: " .. tok) end
        if not name:match("^[A-Za-z_][A-Za-z0-9_%-%.]*$") then
          fail(r.source, item_line, "invalid component keyword: " .. tok)
        end
        if lines[name] ~= nil then
          fail(r.source, item_line, "duplicate component :" .. name)
        end
        lines[name] = item_line
        group[#group + 1] = name
      end
      if #group == 0 then fail(r.source, g_line, "level group cannot be empty") end
      groups[#groups + 1] = group
    end
  end

  if peek(r) ~= nil then fail(r.source, r.line, "unexpected trailing content") end
  if groups == nil or #groups == 0 then fail(r.source, r.line, "missing or empty :levels") end
  return groups, lines
end

-- 解析完整 EDN 值为 Lua 表（供解析 uml-viewer ir 输出使用）。
local function parse_val(r)
  skip_ws(r)
  local ch = peek(r)
  if not ch then fail(r.source, r.line, "unexpected end of input") end
  local start_line = r.line

  if ch == '"' then
    local val = read_string_raw(r)
    return val
  elseif ch == "[" or ch == "(" then
    local close_ch = ch == "[" and "]" or ")"
    r.pos = r.pos + 1
    local arr = {}
    while true do
      local nxt = peek(r)
      if not nxt then fail(r.source, start_line, "unterminated vector") end
      if nxt == close_ch then
        r.pos = r.pos + 1
        return arr
      end
      arr[#arr + 1] = parse_val(r)
    end
  elseif ch == "#" and r.src:sub(r.pos, r.pos + 1) == "#{" then
    r.pos = r.pos + 2
    local arr = {}
    while true do
      local nxt = peek(r)
      if not nxt then fail(r.source, start_line, "unterminated set") end
      if nxt == "}" then
        r.pos = r.pos + 1
        return arr
      end
      arr[#arr + 1] = parse_val(r)
    end
  elseif ch == "{" then
    r.pos = r.pos + 1
    local tbl = {}
    while true do
      local nxt = peek(r)
      if not nxt then fail(r.source, start_line, "unterminated map") end
      if nxt == "}" then
        r.pos = r.pos + 1
        return tbl
      end
      local k = parse_val(r)
      local v = parse_val(r)
      tbl[k] = v
    end
  elseif ch == "]" or ch == "}" or ch == ")" then
    fail(r.source, start_line, "unexpected closing delimiter " .. ch)
  else
    local raw = read_atom_raw(r)
    if raw == "true" then return true end
    if raw == "false" then return false end
    if raw == "nil" then return nil end
    if raw:sub(1, 1) == ":" then return raw end
    local num = tonumber(raw)
    if num ~= nil then return num end
    return raw
  end
end

function M.parse_value(text, source)
  local r = new_reader(text, source or "<ir>")
  local val = parse_val(r)
  if peek(r) ~= nil then fail(r.source, r.line, "unexpected trailing content") end
  return val
end

return M
