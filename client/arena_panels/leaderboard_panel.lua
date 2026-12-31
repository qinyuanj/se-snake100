-- 只读投影服务端 leaderboard 消息的 entries/rank/value，不本地重排或计入 NPC。
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")
local Tokens = require("client.arena_panels.ui_tokens")
local Layout = require("client.arena_panels.ui_layout")
local PanelBase = require("client.arena_panels.panel_base")

local LIMITS, ERRORS = Protocol.LIMITS, Protocol.ERRORS
local BOARD_IDS, PLATFORM_META = Protocol.LEADERBOARD_BOARDS, Protocol.PLATFORM_LEADERBOARD_BOARDS
local MESSAGE_TYPES = Protocol.MESSAGE_TYPES
local PLAYER_KIND, NPC_KIND = Protocol.ENTITY_KINDS.PLAYER, Protocol.ENTITY_KINDS.NPC
local MAX_ENTRIES, MAX_RANK, MAX_SCORE = LIMITS.MAX_LEADERBOARD_ENTRIES, LIMITS.MAX_RANK, LIMITS.MAX_SCORE
local MAX_ACCOUNT_ID_BYTES, MAX_DISPLAY_NAME_BYTES = LIMITS.MAX_ACCOUNT_ID_BYTES, LIMITS.MAX_DISPLAY_NAME_BYTES

local expect, place, place_rect = PanelBase.expect, PanelBase.place, PanelBase.place_rect
local valid_resolution = Layout.Util.valid_resolution
local number_text, is_int_range = PanelBase.number_text, PanelBase.is_int_range
local set_visible_list = PanelBase.set_visible_list

local PODIUM_SIZE = 3
local REQUIRED_METHODS = { "create_label", "create_button", "create_container", "create_image" }
local RANK_CAPTION, PLAYER_CAPTION, EMPTY_BOARD_TEXT = "排名", "玩家", "暂无上榜数据"

local BOARDS = {
  { id = BOARD_IDS.KILLS, title = "人屠榜", short = "人屠", value_caption = "击杀" },
  { id = BOARD_IDS.REVIVES, title = "复活榜", short = "复活", value_caption = "复活" },
}
local PLATFORM_BOARDS = {
  { meta = PLATFORM_META.CONTRIBUTION, title = "贡献榜", capability_text = "平台贡献榜暂未开放" },
  { meta = PLATFORM_META.COINS, title = "投币榜", capability_text = "平台投币榜暂不可用" },
}

---@class ClientLeaderboardPanel: ClientPanelRuntime
---@field _m table
---@field _modal_rect ClientUiRect
---@field _visible SpokeState
---@field _selected SpokeState
---@field _revisions table<string, SpokeState>
local LeaderboardPanel = {}
LeaderboardPanel.__index = LeaderboardPanel
PanelBase.bind_runtime(LeaderboardPanel)

local function clbl(panel, parent, name, color, bold, align, text)
  return PanelBase.create_label(panel, name, parent, color, bold,
    Tokens.FONT_SIZE.CAPTION, align, Tokens.Z.MODAL_CONTENT, text, "slot")
end

---@param factory ClientPanelFactory
---@return ClientLeaderboardPanel
function LeaderboardPanel.new(factory, options)
  options = options or {}
  local states, bviews, bviews_id, pviews = {}, {}, {}, {}
  for i, def in ipairs(BOARDS) do
    local pool_b, pool_v, entries = {}, {}, {}
    for k = 1, MAX_ENTRIES do
      local e = { rank = 0, account_id = "", value = 0, rank_text = "", value_text = "", display_text = "" }
      pool_b[k], pool_v[k] = e, PanelBase.readonly(e)
    end
    local b = {
      id = def.id, title = def.title, rank_caption = RANK_CAPTION, player_caption = PLAYER_CAPTION,
      value_caption = def.value_caption, empty_text = EMPTY_BOARD_TEXT,
      data_version = nil, has_data = false, entry_count = 0, entries = PanelBase.readonly(entries),
    }
    local view = PanelBase.readonly(b)
    local personal = {}
    states[def.id] = { backing = b, entries = entries, pool_b = pool_b, pool_v = pool_v,
      personal = personal, personal_view = PanelBase.readonly(personal) }
    bviews[i], bviews_id[def.id] = view, view
  end
  for i, row in ipairs(PLATFORM_BOARDS) do
    local meta = row.meta
    pviews[i] = PanelBase.readonly({
      id = meta.id, title = row.title, source = meta.source,
      self_hosted = meta.self_hosted, capability_text = row.capability_text,
    })
  end
  local backing = {
    visible = true, selected_board = BOARD_IDS.KILLS,
    boards = PanelBase.readonly(bviews), boards_by_id = PanelBase.readonly(bviews_id),
    platform_boards = PanelBase.readonly(pviews),
  }
  return PanelBase.base(factory, "LeaderboardPanel", REQUIRED_METHODS, {
    _m = { backing = backing, states = states, metrics = Layout.new_leaderboard_grid(), chrome = {}, tabs = {},
      rows = {}, podium = {},
      on_close = options.on_close, on_coins = options.on_coins, battle = Spoke.State.new(false), shown = 0,
      coins = { id = PLATFORM_META.COINS.id, entries = {}, entry_count = 0, revision = Spoke.State.new(0) } },
    _view = PanelBase.readonly(backing), _modal_rect = Layout.new_rect(),
    _visible = Spoke.State.new(true), _selected = Spoke.State.new(BOARDS[1].id),
    _revisions = { [BOARD_IDS.KILLS] = Spoke.State.new(0), [BOARD_IDS.REVIVES] = Spoke.State.new(0) },
  }, LeaderboardPanel)
end

---@return ClientLeaderboardPanel
function LeaderboardPanel:Init()
  if not PanelBase.begin_init(self) then return self end
  local factory, m, C, F, Z = self._factory, self._m, Tokens.COLOR, Tokens.FONT_SIZE, Tokens.Z
  m.mask, m.bg = PanelBase.modal_shell(self, "leaderboard", nil, "slot")
  local bg = m.bg
  m.title = PanelBase.create_label(self, "leaderboard_title", bg, C.TEXT_DARK, true, F.TITLE, "center",
    Z.MODAL_LABEL, "排行榜", "slot", m.chrome)
  local function button(name, text, action)
    local btn = PanelBase.create_button(self, name, {
      parent = bg, image = Tokens.ASSET.ROUND_RECT, color = C.CARD_WHITE,
      text_color = C.TEXT_DARK, z_order = Z.MODAL_CONTENT,
    }, text, "slot")
    if btn.on_click == nil or not btn:on_click(function()
      if self._disposed or not self._visible:now() then return end
      action()
      if factory._flush_panel ~= nil then factory:_flush_panel() end
    end) then error("UI 工厂绑定榜签失败: " .. name, 2) end
    return btn
  end
  m.close = button("leaderboard_close", "关闭", function()
    if m.on_close then m.on_close() else self:set_visible(false) end
  end)
  local function add_tab(id, text, platform, short)
    local name = platform and "leaderboard_platform_" .. id or "leaderboard_tab_" .. id
    local btn = button(name, text, function()
      if platform and m.battle:now() then return end
      self._selected:set(id)
      m.backing.selected_board = id
      PanelBase.sync(self)
      if id == m.coins.id and m.on_coins then m.on_coins() end
    end)
    m.tabs[#m.tabs + 1] = { id = id, button = btn, platform = platform, title = text, short = short }
  end
  for _, def in ipairs(BOARDS) do add_tab(def.id, def.title, false, def.short) end
  for _, def in ipairs(PLATFORM_BOARDS) do add_tab(def.meta.id, def.title, true) end
  local function row(parent, prefix, card)
    local rank = clbl(self, parent, prefix .. "_rank", C.TEXT_DARK, true, card and "center" or "left", "")
    local player = clbl(self, parent, prefix .. "_player", C.TEXT_DARK, false, card and "center" or "left", "")
    local value = clbl(self, parent, prefix .. "_value", C.TEXT_GOLD, true, card and "center" or "right", "")
    return { rank = rank, player = player, value = value, card = card, nodes = { rank, player, value, card } }
  end
  for index = 1, PODIUM_SIZE do
    local prefix = "leaderboard_podium_" .. index
    local opts = PanelBase.card_opts(bg, index == 1 and C.CARD_SELECTED or C.CARD_CREAM)
    local card = PanelBase.create_image(self, prefix, opts, "slot")
    m.podium[index] = row(card, prefix, card)
  end
  m.empty = clbl(self, bg, "leaderboard_empty", C.TEXT_SUB, false, "center", EMPTY_BOARD_TEXT)
  m.list = PanelBase.create_container(self, "leaderboard_list", { parent = bg, scroll = true }, "slot")
  m.content = PanelBase.create_container(self, "leaderboard_content", { parent = m.list }, "slot")
  for index = 1, MAX_ENTRIES do
    m.rows[index] = row(m.content, "leaderboard_row_" .. index)
    m.coins.entries[index] = {}
  end
  m.mine = PanelBase.create_image(self, "leaderboard_self", PanelBase.card_opts(bg, C.CARD_SELECTED), "slot")
  m.rank = clbl(self, m.mine, "leaderboard_self_rank", C.TEXT_DARK, true, "left", "")
  m.value = clbl(self, m.mine, "leaderboard_self_value", C.TEXT_DARK, true, "right", "")
  m.personal = { m.mine, m.rank, m.value }
  self._initialized = true
  return self
end

---@param source table?
---@return table
function LeaderboardPanel:Update(source)
  PanelBase.assert_init(self, "LeaderboardPanel")
  if self._disposed then return self._view end
  if type(source) == "table" and (source.type == MESSAGE_TYPES.LEADERBOARD or source.type == MESSAGE_TYPES.COIN_LEADERBOARD
    or (source.type == nil and source.board ~= nil and source.entries ~= nil)) then
    self:apply_message(source)
  else
    PanelBase.sync(self)
  end
  return self._view
end

local function valid_name(name)
  return name == nil or (type(name) == "string" and #name > 0 and #name <= MAX_DISPLAY_NAME_BYTES
    and not name:find("\0", 1, true))
end

local function apply_coins(panel, message)
  local valid, err = Protocol.validate_message(message)
  if not valid then return false, err end
  local coins = panel._m.coins
  if coins.seq and message.seq < coins.seq then return false, "stale_leaderboard_version" end
  coins.seq, coins.available = message.seq, message.available
  coins.entry_count = message.available and #message.entries or 0
  for index = 1, coins.entry_count do
    local item, row = message.entries[index], coins.entries[index]
    row.rank_text, row.display_text, row.value_text = number_text(item.rank), item.display_name, number_text(item.value)
  end
  PanelBase.bump(coins.revision)
  PanelBase.sync(panel)
  return true
end

---@param message table?
---@return boolean, string?
function LeaderboardPanel:apply_message(message)
  PanelBase.assert_init(self, "LeaderboardPanel")
  if self._disposed then return false, "disposed" end
  if type(message) == "table" and message.type == MESSAGE_TYPES.COIN_LEADERBOARD then
    return apply_coins(self, message)
  end
  if type(message) ~= "table" or (message.type ~= nil and message.type ~= MESSAGE_TYPES.LEADERBOARD) then
    return false, ERRORS.INVALID_PAYLOAD
  end
  if message.version ~= nil and message.version ~= Protocol.VERSION then return false, ERRORS.VERSION_MISMATCH end
  if message.channel ~= nil and message.channel ~= Protocol.CHANNELS.LEADERBOARD then
    return false, ERRORS.CHANNEL_MISMATCH
  end
  local board_id, ver, raw_entries = message.board, message.data_version, message.entries
  local state = self._m.states[board_id]
  if state == nil or not is_int_range(ver, 0, MAX_SCORE) or type(raw_entries) ~= "table"
    or #raw_entries > MAX_ENTRIES then return false, ERRORS.INVALID_FIELD end
  if state.backing.data_version ~= nil and ver < state.backing.data_version then
    return false, "stale_leaderboard_version"
  end
  for i = 1, #raw_entries do
    local raw = raw_entries[i]
    if type(raw) ~= "table" or not is_int_range(raw.rank, 1, MAX_RANK) or not is_int_range(raw.value, 0, MAX_SCORE)
      or type(raw.account_id) ~= "string" or #raw.account_id < 1 or #raw.account_id > MAX_ACCOUNT_ID_BYTES
      or (raw.kind ~= nil and raw.kind ~= PLAYER_KIND and raw.kind ~= NPC_KIND)
      or not valid_name(raw.display_name) then
      return false, ERRORS.INVALID_FIELD
    end
  end

  local mine, personal = message.self_entry, state.personal
  local changed = state.backing.self_entry ~= nil and mine == nil
  if mine ~= nil then
    local unavailable = type(mine) == "table" and mine.rank_unavailable == true
    if type(mine) ~= "table" or type(mine.ranked) ~= "boolean" or not is_int_range(mine.value, 0, MAX_SCORE)
      or (mine.rank_unavailable ~= nil and type(mine.rank_unavailable) ~= "boolean")
      or (mine.rank ~= nil and (not mine.ranked or not is_int_range(mine.rank, 1, MAX_RANK)))
      or (unavailable and mine.rank ~= nil)
      or not valid_name(mine.display_name) then return false, ERRORS.INVALID_FIELD end
    changed = state.backing.self_entry == nil or personal.ranked ~= mine.ranked or personal.rank ~= mine.rank
      or personal.value ~= mine.value or personal.display_name ~= mine.display_name
      or personal.unavailable ~= unavailable
    personal.ranked, personal.rank, personal.value, personal.display_name, personal.unavailable =
      mine.ranked, mine.rank, mine.value, mine.display_name, unavailable
  end
  state.backing.self_entry = mine and state.personal_view or nil
  local entries, old_count, accepted = state.entries, #state.entries, 0
  for i = 1, #raw_entries do
    local raw = raw_entries[i]
    if raw.kind ~= NPC_KIND then
      accepted = accepted + 1
      local e, disp = state.pool_b[accepted], raw.display_name or raw.account_id
      if accepted > old_count or e.rank ~= raw.rank or e.value ~= raw.value or e.display_text ~= disp then
        changed = true
      end
      e.rank, e.account_id, e.value = raw.rank, raw.account_id, raw.value
      e.rank_text, e.value_text, e.display_text = number_text(raw.rank), number_text(raw.value), disp
      entries[accepted] = state.pool_v[accepted]
    end
  end
  for i = accepted + 1, old_count do entries[i] = nil end
  changed = changed or old_count ~= accepted
  state.backing.data_version, state.backing.entry_count, state.backing.has_data = ver, accepted, true
  if changed then PanelBase.bump(self._revisions[board_id]) end
  PanelBase.sync(self)
  return true, nil
end

local function layout_nodes(self, sw, sh, battle)
  local st, m = self._m, self._m.metrics
  Layout.leaderboard_grid(self._frame, m, self._modal_rect, battle)
  place(self, st.mask, 0, 0, sw, sh, nil, sh)
  place_rect(self, st.bg, self._modal_rect, nil, sh)
  place_rect(self, st.title, m.title_rect, m.tf)
  place_rect(self, st.close, m.close_rect, m.sf)
  for index, tab in ipairs(st.tabs) do
    if not battle or not tab.platform then
      place_rect(self, tab.button, m.tab_rects[index], m.sf)
      if tab.short then expect(self, tab.button, "set_text", m.compact_header and tab.short or tab.title) end
    end
  end
  if not battle then
    for index, row in ipairs(st.podium) do
      local cells = m.podium_cells[index]
      place_rect(self, row.card, m.podium_rects[index])
      place_rect(self, row.rank, cells[1], m.sf)
      place_rect(self, row.player, cells[2], m.sf)
      place_rect(self, row.value, cells[3], m.sf)
    end
  end
  place_rect(self, st.mine, m.self_rect)
  place_rect(self, st.rank, m.self_rank_rect, m.sf)
  place_rect(self, st.value, m.self_value_rect, m.sf)
  place_rect(self, st.empty, m.empty_rect, m.sf)
end

function LeaderboardPanel:set_battle(battle)
  if self._disposed then return false end
  local state = self._m
  if battle and not state.states[self._selected:now()] then
    self._selected:set(BOARD_IDS.KILLS)
    state.backing.selected_board = BOARD_IDS.KILLS
  end
  state.battle:set(battle == true)
  return PanelBase.sync(self)
end

---@param sw number
---@param sh number
---@return boolean
function LeaderboardPanel:Relayout(sw, sh) return PanelBase.relayout(self, sw, sh, nil, "LeaderboardPanel", false) end

---@param visible boolean
---@return boolean
function LeaderboardPanel:set_visible(visible)
  PanelBase.assert_init(self, "LeaderboardPanel")
  if self._disposed then return true end
  self._visible:set(visible == true)
  self._m.backing.visible = visible == true
  return PanelBase.sync(self)
end

local function board_value(value, grid)
  local text = number_text(value)
  if not grid.wrap_value or #text <= grid.value_digits then return text end
  local hundred_millions, ten_thousands = math.floor(value / 100000000), math.floor(value / 10000) % 10000
  local prefix = hundred_millions > 0 and hundred_millions .. "亿" or ""
  if ten_thousands > 0 then prefix = prefix .. ten_thousands .. "万" end
  local units = value % 10000
  return units == 0 and prefix or prefix .. "\n" .. units
end

local function player_name(text, grid)
  if not grid or not grid.player_w then return text end
  local limit = math.floor(grid.player_w / grid.sf)
  local count, last = 0, 1
  for index = 1, #text do
    local byte = text:byte(index)
    if byte < 128 or byte >= 192 then
      count = count + 1
      if count == limit then last = index end
      if count > limit then return text:sub(1, last - 1) .. "…" end
    end
  end
  return text
end

local function project_row(panel, row, entry, grid)
  set_visible_list(panel, row.nodes, entry ~= nil)
  expect(panel, row.rank, "set_text", entry and entry.rank_text or "")
  expect(panel, row.player, "set_text", entry and player_name(entry.display_text, grid) or "")
  expect(panel, row.value, "set_text", entry and (grid and board_value(entry.value, grid) or entry.value_text) or "")
end

local function project_entries(panel, board, battle)
  local state, grid = panel._m, panel._m.metrics
  local total = board and board.entry_count or 0
  local first = battle and 0 or math.min(total, PODIUM_SIZE)
  for index, row in ipairs(state.podium) do
    project_row(panel, row, index <= first and board.entries[index] or nil)
  end
  local count = total - first
  expect(panel, state.list, "set_visible", count > 0)
  expect(panel, state.content, "set_visible", count > 0)
  if grid.inner and count > 0 then
    place_rect(panel, state.list, grid.list_rect)
    place_rect(panel, state.content, Layout.leaderboard_content(grid, count))
    expect(panel, state.list, "reset_scroll", board.id, count)
  end
  for index = 1, math.max(state.shown, count) do
    local row = state.rows[index]
    project_row(panel, row, index <= count and board.entries[index + first] or nil, battle and grid or nil)
    if grid.inner and index <= count then
      local rank_rect, player_rect, value_rect = Layout.leaderboard_row(grid, index)
      place_rect(panel, row.rank, rank_rect, grid.sf)
      place_rect(panel, row.player, player_rect, grid.sf)
      place_rect(panel, row.value, value_rect, grid.sf)
    end
  end
  state.shown = count
end

local function personal_rank(mine)
  if not mine then return "—" end
  if not mine.ranked then return "未上榜" end
  return mine.rank and number_text(mine.rank) or "已上榜"
end

---@param builder ClientPanelScope
function LeaderboardPanel:attach_spoke(builder)
  PanelBase.assert_init(self, "LeaderboardPanel", "榜单面板")
  local st = self._m
  local selected = builder:call(Spoke.Memo.new(function(read)
    return read:d(self._visible) and read:d(self._selected) or false
  end))
  PanelBase.effect(self, builder, function(panel, effect)
    local id, battle = effect:d(selected), effect:d(st.battle)
    local width, height = effect:d(panel._width), effect:d(panel._height)
    if st.layout_battle ~= battle then
      panel._layout_width, st.layout_battle = nil, battle
    end
    if valid_resolution(width) and valid_resolution(height) then
      PanelBase.apply_layout(panel, width, height, layout_nodes, battle)
    end
    local visible, board = id ~= false, panel._view.boards_by_id[id]
    if board then effect:d(panel._revisions[id]) end
    set_visible_list(panel, st.chrome, visible)
    expect(panel, st.title, "set_visible", visible and not st.metrics.compact_header)
    expect(panel, st.mask, "set_visible", visible and not battle)
    expect(panel, st.bg, "set_visible", visible)
    expect(panel, st.close, "set_visible", visible)
    for _, tab in ipairs(st.tabs) do
      expect(panel, tab.button, "set_visible", visible and not (battle and tab.platform))
      expect(panel, tab.button, "set_rgba", id == tab.id and Tokens.COLOR.CARD_SELECTED or Tokens.COLOR.CARD_WHITE)
    end
    local empty = EMPTY_BOARD_TEXT
    for _, platform in ipairs(PLATFORM_BOARDS) do
      if platform.meta.id == id then empty = platform.capability_text end
    end
    if id == st.coins.id then
      effect:d(st.coins.revision)
      if st.coins.available then empty = EMPTY_BOARD_TEXT end
      board = st.coins
    end
    expect(panel, st.empty, "set_visible", visible and (not board or board.entry_count == 0))
    expect(panel, st.empty, "set_text", empty)
    project_entries(panel, board, battle)
    local mine = board and board.self_entry
    set_visible_list(panel, st.personal, st.states[id] ~= nil)
    local rank = personal_rank(mine)
    local compact = mine and mine.rank and st.metrics.rank_digits and #rank > st.metrics.rank_digits
    local prefix = compact and "名次 " or "我的名次 "
    if st.metrics.wrap_value then prefix = "我的名次\n" end
    expect(panel, st.rank, "set_text", mine and mine.unavailable and "名次暂不可用" or prefix .. rank)
    expect(panel, st.value, "set_text", mine and board_value(mine.value, st.metrics) or "—")
  end)
end

return LeaderboardPanel
