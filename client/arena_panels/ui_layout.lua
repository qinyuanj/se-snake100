-- 客户端 UI 统一布局模型：多画幅双轴缩放、CoreGui 顶部禁区与安全区、战斗区与模态区几何及布局工具。
--
-- 约定：
--   1. 动态节点在运行期统一纯 Lua 原地重排，禁止依赖声明式适配字段。
--   2. 缩放取双轴最小值并做上下限钳制；CoreGui 顶部禁区按实机校准包络换算。
--   3. 统一左上角逻辑坐标原点（x 向右、y 向下）；引擎左下原点由宿主适配层换算：
--      顶层节点 y_eui = 屏高 - 逻辑 y - 节点高；容器子节点 y_eui = 父高 - 局部逻辑 y - 节点高。
--   4. 本模块为纯 Lua 计算层，禁止引用任何引擎全局。
local ReviveConfig = require("client.arena_panels.revive_config")
local Tokens = require("client.arena_panels.ui_tokens")

---@class ClientUiRect
---@field x number
---@field y number
---@field w number
---@field h number

---@class ClientUiLayoutFrame
---@field width number
---@field height number
---@field scale number
---@field core_scale number
---@field is_wide boolean
---@field is_portrait boolean
---@field safe_x number
---@field safe_bottom number
---@field margin number
---@field bottom_margin number
---@field modal_top number
---@field modal_avail_width number
---@field modal_avail_height number
---@field content_left number
---@field content_right number
---@field scene_core ClientUiRect
---@field combat_banner ClientUiRect
---@field hud_top number
---@field hud_pad number
---@field hud_primary_height number
---@field hud_attribute_height number
---@field hud_row_gap number
---@field badge_width number
---@field badge_height number
---@field badge_gap number
---@field badge_icon ClientUiRect
---@field badge_name ClientUiRect
---@field badge_protection_name ClientUiRect
---@field badge_time ClientUiRect
---@field hud_card ClientUiRect
---@field hud_status ClientUiRect
---@field leaderboard_toggle ClientUiRect
---@field narrow_hud boolean
---@field shop_toggle ClientUiRect
---@field menu_font integer
---@field tight_hud boolean
---@field joystick ClientUiRect
---@field skill_button ClientUiRect
---@field skill_button_disc ClientUiRect
---@field skill_button_icon ClientUiRect
---@field skill_button_caption ClientUiRect
---@field skill_caption_font integer
---@field gm_drawer ClientUiRect
---@field gm_toggle ClientUiRect
---@field core_top_left ClientUiRect
---@field core_top_right ClientUiRect

local LayoutUtil = {}

---@param v unknown
---@return boolean
function LayoutUtil.valid_resolution(v) return type(v) == "number" and v == v and v > 0 and v ~= math.huge end

---@param base_size number
---@param scale number
---@param min_font_size integer
---@return integer
function LayoutUtil.scaled_font(base_size, scale, min_font_size)
  local size = math.floor(base_size * scale + 0.5)
  return size < min_font_size and min_font_size or size
end

---@param value number
---@return integer
function LayoutUtil.round4(value) return math.floor(value / 4 + 0.5) * 4 end

local round4, valid_resolution = LayoutUtil.round4, LayoutUtil.valid_resolution

local Layout = {
  Util = LayoutUtil,
  REFERENCE_WIDTH = 1920, REFERENCE_HEIGHT = 1080, MIN_SCALE = 0.55, MAX_SCALE = 1.35,
  MIN_FONT_SIZE = 16,
  WIDE_ASPECT = 1.95, WIDE_SIDE_RATIO = 0.045, NARROW_SIDE_RATIO = 0.025,
  MODAL_TOP_INSET = 196, MODAL_TOP_RATIO = 0.18,
  HUD_TOP = 24, HUD_WIDTH = 348, HUD_PAD = 8, HUD_ROW_GAP = 8,
  HUD_BADGE_COLUMNS = 3, HUD_BADGE_ROWS = 2,
  TOGGLE_WIDTH = 160, TOGGLE_HEIGHT = 56, TOGGLE_MIN_WIDTH = 96, TOGGLE_MIN_HEIGHT = 40,
  JOYSTICK_SIZE = 160, JOYSTICK_MIN_SIZE = 120, SKILL_BUTTON_SIZE = 264, SKILL_BUTTON_MIN_SIZE = 120,
  SKILL_DISC_SIZE = 244, SKILL_ICON_SIZE = 220,
  SKILL_CAPTION_HEIGHT = 56, SKILL_CAPTION_CHARS = 4, SKILL_INSET = 48,
  GM_WIDTH = 440, GM_MIN_WIDTH = 280, GM_HEIGHT = 580,
  GM_TOGGLE_WIDTH = 128, GM_TOGGLE_HEIGHT = 52, GM_TOGGLE_MIN_HEIGHT = 36, GAP = 12,
}

local function s4(base, scale, min_v) return math.max(min_v, round4(base * scale)) end

local function floor4(value) return math.floor(value / Tokens.GRID) * Tokens.GRID end

local function ceil4(value) return math.ceil(value / Tokens.GRID) * Tokens.GRID end

local function set_rect(rect, x, y, width, height)
  rect.x, rect.y, rect.w, rect.h = x, y, width, height
  return rect
end

local GAP_SM = 8
local BOARD_HEIGHT_RATIO, BOARD_MAX_WIDTH = 0.47, 348
local BOARD_LIMITS = require("common.arena_messages.api").Protocol.LIMITS
local RANK_PREFIX_CHARS = 5
local RANK_DIGITS, SELF_VALUE_CHARS = #tostring(BOARD_LIMITS.MAX_RANK), #tostring(BOARD_LIMITS.MAX_SCORE)
local SELF_RANK_CHARS = RANK_PREFIX_CHARS + RANK_DIGITS
-- Blade100 上线实机与贪吃蛇标注图按有效宽 1920 换算，取两图外包络。
-- 左栏含返回和购物车，右栏含 Studio 中可能缺席的语音、聊天和表情。
local RAIL_OUTER, RAIL_TOP = 24, 52
local LEFT_INSET, LEFT_BOTTOM = 148, 584
local RIGHT_INSET, RIGHT_BOTTOM = 160, 580
local HUD_MIN_WIDTH = (Layout.MIN_FONT_SIZE * 4 + Tokens.GRID) * Layout.HUD_BADGE_COLUMNS - Tokens.GRID

---@return ClientUiRect
function Layout.new_rect() return { x = 0, y = 0, w = 0, h = 0 } end

Layout.SCENE_SKILL_SIZE = Tokens.GRID * 10

function Layout.skill_mark_rect(layer, size)
  local half, scale = size / 2, size / 32
  return half + layer[3] * scale, half + layer[4] * scale, layer[5] * scale, layer[6] * scale
end

---@param rect ClientUiRect
---@return number
function Layout.rect_right(rect) return rect.x + rect.w end

---@param rect ClientUiRect
---@return number
function Layout.rect_bottom(rect) return rect.y + rect.h end

---@return ClientUiLayoutFrame
function Layout.new_frame()
  return {
    width = 0, height = 0, scale = 1, core_scale = 1, is_wide = false, is_portrait = false,
    safe_x = 0, safe_bottom = 0, margin = 0, bottom_margin = 0,
    modal_top = 0, modal_avail_width = 0, modal_avail_height = 0, content_left = 0, content_right = 0,
    scene_core = Layout.new_rect(), combat_banner = Layout.new_rect(), shop_toggle = Layout.new_rect(), menu_font = 0,
    tight_hud = false,
    hud_top = 0, hud_pad = 0, hud_primary_height = 0, hud_attribute_height = 0, hud_row_gap = 0,
    badge_width = 0, badge_height = 0, badge_gap = 0,
    badge_icon = Layout.new_rect(), badge_name = Layout.new_rect(),
    badge_protection_name = Layout.new_rect(), badge_time = Layout.new_rect(),
    hud_card = Layout.new_rect(), hud_status = Layout.new_rect(),
    leaderboard_toggle = Layout.new_rect(), narrow_hud = false,
    joystick = Layout.new_rect(), skill_button = Layout.new_rect(),
    skill_button_disc = Layout.new_rect(), skill_button_icon = Layout.new_rect(),
    skill_button_caption = Layout.new_rect(), skill_caption_font = Layout.MIN_FONT_SIZE,
    gm_drawer = Layout.new_rect(), gm_toggle = Layout.new_rect(),
    core_top_left = Layout.new_rect(), core_top_right = Layout.new_rect(),
  }
end

local function device_bounds(frame, sw, sh)
  local raw_scale = math.min(sh / Layout.REFERENCE_HEIGHT, sw / Layout.REFERENCE_WIDTH)
  local scale = math.max(Layout.MIN_SCALE, math.min(Layout.MAX_SCALE, raw_scale))
  local is_wide, is_portrait = (sw / sh) >= Layout.WIDE_ASPECT, sw < sh
  local safe_x = round4(is_wide and (sw * Layout.WIDE_SIDE_RATIO) or (sw * Layout.NARROW_SIDE_RATIO))
  local safe_bottom = round4(is_wide and (18 * scale) or 0)
  frame.width, frame.height = sw, sh
  frame.scale, frame.core_scale = scale, math.min(raw_scale, 1)
  frame.is_wide, frame.is_portrait = is_wide, is_portrait
  frame.safe_x, frame.safe_bottom = safe_x, safe_bottom
  frame.margin = round4(math.max(safe_x, 24 * scale))
  frame.bottom_margin = round4(math.max(24 * scale, 16 * scale + safe_bottom))
end

local function protect_scene(frame)
  local left, top = floor4(frame.width / 4), floor4(frame.height / 5)
  set_rect(frame.scene_core, left, top, frame.width - left * 2, frame.height - top * 2)
end

-- 高竖屏相机映射到 1920 宽逻辑根，入口和商城沿用复活双卡的大字档。
local function is_tall_portrait(frame)
  return frame.is_portrait and frame.scale >= 1 and frame.height >= Layout.REFERENCE_HEIGHT * 2
end

local function native_controls(frame)
  local sw, sh, scale = frame.width, frame.height, frame.scale
  local ratio = sw / Layout.REFERENCE_WIDTH
  local outer, top = floor4(RAIL_OUTER * ratio), floor4(RAIL_TOP * ratio)
  local left, right = LEFT_INSET * ratio, RIGHT_INSET * ratio
  local left_bottom, right_bottom = ceil4(LEFT_BOTTOM * ratio), ceil4(RIGHT_BOTTOM * ratio)
  set_rect(frame.core_top_left, outer, top, ceil4(left) - outer, left_bottom - top)
  set_rect(frame.core_top_right, sw - ceil4(right), top, ceil4(right) - outer, right_bottom - top)

  left, right = round4(left), round4(right)
  local gap = s4(GAP_SM, scale, Tokens.GRID)
  local below_rails = math.max(left_bottom, right_bottom) + gap
  frame.hud_top = s4(Layout.HUD_TOP, scale, Tokens.GRID)
  frame.content_left = math.max(frame.margin, left + Tokens.GRID)
  frame.content_right = sw - math.max(frame.margin, right + gap)
  local tw = s4(Layout.TOGGLE_WIDTH, scale, Layout.TOGGLE_MIN_WIDTH)
  local th = s4(Layout.TOGGLE_HEIGHT, scale, Layout.TOGGLE_MIN_HEIGHT)
  local tall = is_tall_portrait(frame)
  if tall then
    th = math.max(th, round4(Layout.TOGGLE_HEIGHT * sh / Layout.REFERENCE_HEIGHT))
    tw = math.min(floor4((frame.content_right - sw / 2 - Layout.GAP) / 2), tw * 2)
  end
  frame.menu_font = LayoutUtil.scaled_font(Tokens.FONT_SIZE.BUTTON, tall and scale * 2 or scale, Layout.MIN_FONT_SIZE)
  set_rect(frame.leaderboard_toggle, 0, frame.hud_top, tw, th)
  if frame.is_portrait then frame.hud_top = frame.hud_top + th + gap end
  frame.modal_top = round4(math.max(Layout.MODAL_TOP_INSET * frame.core_scale, sh * Layout.MODAL_TOP_RATIO)) + gap
  local side = frame.margin
  if frame.modal_top < below_rails then side = math.max(side, left + gap, right + gap) end
  frame.modal_avail_width = sw - side * 2
end

local function centered_square(rect, side, size)
  local inset = (side - size) / 2
  set_rect(rect, inset, inset, size, size)
end

function Layout.skill_face(frame, pop_remaining, down)
  local disc, icon = frame.skill_button_disc, frame.skill_button_icon
  local inset = round4((disc.w - icon.w) * pop_remaining / 4)
  local shift = down and disc.y or 0
  return disc.x + inset, disc.y + inset + shift, disc.w - 2 * inset, icon.y + shift
end

function Layout.skill_wave(frame, remaining)
  local hit = frame.skill_button
  local inset = round4(frame.skill_button_icon.x * remaining)
  local size = hit.w - inset * 2
  return hit.x + inset, hit.y + inset, size, size
end

local function battle_width(frame)
  local width = math.min(frame.content_right - Layout.rect_right(frame.scene_core), BOARD_MAX_WIDTH * frame.scale)
  if frame.is_portrait then width = math.max(width, HUD_MIN_WIDTH) end
  return floor4(width)
end

local function board_chrome(grid, scale, width, battle)
  local gap = s4(8, scale, 4)
  local pad = battle and gap or Tokens.STRETCH.MODAL_PANEL.left
  local inner = width - pad * 2
  local small = LayoutUtil.scaled_font(Tokens.FONT_SIZE.CAPTION, scale, Layout.MIN_FONT_SIZE)
  if battle then
    small = math.max(Layout.MIN_FONT_SIZE, math.min(small, math.floor((inner - gap * 2) / SELF_RANK_CHARS)))
  end
  local title_token = battle and Tokens.FONT_SIZE.SUBTITLE or Tokens.FONT_SIZE.TITLE
  local title = LayoutUtil.scaled_font(title_token, scale, Layout.MIN_FONT_SIZE)
  local height = s4(battle and 44 or 56, scale, 32)
  local close = math.max(height, small * 2 + gap)
  local tabs = battle and 2 or 4
  if battle and inner <= small * 14 then title = small end
  local wrap = inner < title * 3 + close + gap + tabs * (small * 3 + 16 + gap)
  local start = wrap and pad or pad + title * 3 + gap
  local stop = wrap and width - pad or width - pad - close - gap
  grid.tf, grid.sf, grid.th = title, small, height
  grid.left, grid.inner, grid.gap, grid.close = pad, inner, gap, close
  grid.tab_start, grid.tab_w = start, floor4((stop - start - (tabs - 1) * gap) / tabs)
  grid.tab_y = wrap and pad + height + gap or pad
  grid.body_y = grid.tab_y + height + gap
  grid.rh = s4(40, scale, 24)
  grid.stack_self = inner - gap * 2 < (SELF_RANK_CHARS + SELF_VALUE_CHARS) * small
  grid.self_h = grid.stack_self and (small * 2 + gap * 2) or s4(52, scale, 32)
  grid.compact_header = battle and inner < small * 10 + gap * 2
  grid.wrap_value = battle and inner - gap * 2 < SELF_VALUE_CHARS * small
  grid.stack_player = battle and inner < (RANK_DIGITS + 3) * small + gap
  if grid.compact_header then
    grid.tab_w = floor4((inner - close - gap * 2) / 2)
    grid.tab_y = pad
    grid.body_y = pad + height + gap
  end
  if battle then
    local lines = grid.wrap_value and 4 or (grid.stack_player and 3 or 2)
    grid.rh = small * lines + gap
    if grid.wrap_value then grid.self_h = small * 4 end
  end
end

local function reserve_hud(frame, available)
  local scale = frame.scale
  local width = floor4(frame.scene_core.x - frame.content_left)
  if frame.is_portrait then width = math.max(width, HUD_MIN_WIDTH) end
  frame.hud_card.w = math.min(width, s4(Layout.HUD_WIDTH, scale, HUD_MIN_WIDTH))
  frame.hud_pad = s4(Layout.HUD_PAD, scale, Tokens.GRID)
  frame.hud_row_gap = s4(Layout.HUD_ROW_GAP, scale, Tokens.GRID)
  local cell = floor4((frame.hud_card.w - frame.hud_row_gap * 2) / Layout.HUD_BADGE_COLUMNS)
  local line = LayoutUtil.scaled_font(Tokens.FONT_SIZE.CAPTION, scale, Layout.MIN_FONT_SIZE)
  frame.narrow_hud = cell < line * 4
  if frame.narrow_hud then
    frame.tight_hud = true
    frame.hud_pad = 0
    frame.hud_primary_height = LayoutUtil.scaled_font(Tokens.FONT_SIZE.HEADING, scale, Layout.MIN_FONT_SIZE) * 2 + frame.hud_row_gap
    frame.hud_attribute_height = line * 2
    return
  end
  frame.hud_primary_height = s4(Tokens.FONT_SIZE.HEADING + GAP_SM, scale, 24)
  frame.hud_attribute_height = s4(Tokens.FONT_SIZE.CAPTION + GAP_SM, scale, 20)
  local card = frame.hud_pad * 2 + frame.hud_primary_height + frame.hud_row_gap + frame.hud_attribute_height
  local gap = s4(GAP_SM, scale, Tokens.GRID)
  local badges = (line * 2 + Tokens.GRID * 3 + gap) * Layout.HUD_BADGE_ROWS - gap
  local minimum = card + s4(Layout.GAP, scale, 8) + badges + Layout.GAP
  frame.tight_hud = available < minimum
  if not frame.tight_hud then return end
  frame.hud_pad = 0
  frame.hud_primary_height = LayoutUtil.scaled_font(Tokens.FONT_SIZE.HEADING, scale, Layout.MIN_FONT_SIZE)
  frame.hud_attribute_height = line
end

local function hand_controls(frame)
  local sw, sh = frame.width, frame.height
  local margin, bmargin = frame.margin, frame.bottom_margin
  local action_scale = math.min(Layout.MAX_SCALE, math.min(sw, sh) / Layout.REFERENCE_HEIGHT)
  local joy = s4(Layout.JOYSTICK_SIZE, action_scale, Layout.JOYSTICK_MIN_SIZE)
  local joy_top = sh - bmargin - joy
  local joy_x = joy_top < Layout.rect_bottom(frame.core_top_left) and frame.content_left or margin
  set_rect(frame.joystick, joy_x, joy_top, joy, joy)
  local base = math.max(frame.core_scale, Layout.SKILL_BUTTON_MIN_SIZE / Layout.SKILL_BUTTON_SIZE)
  local gap = s4(GAP_SM, base, Tokens.GRID)
  local side = round4(Layout.SKILL_BUTTON_SIZE * base)
  local rail_edge = sw - frame.content_right
  local rail_bottom = Layout.rect_bottom(frame.core_top_right)
  if sh - bmargin - side < rail_bottom then
    side = math.max(Layout.SKILL_BUTTON_MIN_SIZE, math.min(side, floor4(frame.scene_core.x - rail_edge)))
  end
  frame.skill_caption_font = LayoutUtil.scaled_font(Tokens.FONT_SIZE.SUBTITLE, frame.scale, Layout.MIN_FONT_SIZE)
  local height = math.max(frame.skill_caption_font + Tokens.GRID, round4(Layout.SKILL_CAPTION_HEIGHT * frame.scale))
  local pad = s4(Tokens.FONT_SIZE.SUBTITLE, frame.scale, Tokens.SPACE.LG)
  local width = math.min(side, Layout.SKILL_CAPTION_CHARS * frame.skill_caption_font + 2 * pad)
  local bottom = sh - bmargin - side - height - gap
  local limit = frame.is_portrait and math.min(joy_top, frame.scene_core.y) or joy_top
  reserve_hud(frame, limit - frame.hud_top)
  ---@type number
  local min_top = frame.hud_top + floor4(sh * BOARD_HEIGHT_RATIO) + gap
  if side > frame.scene_core.x - rail_edge then min_top = math.max(min_top, rail_bottom - height - gap) end
  local inset = round4(Layout.SKILL_INSET * base)
  local top = math.min(bottom, math.max(min_top, bottom - inset))
  ---@type number
  local edge = margin + inset
  if top + height + gap < rail_bottom then
    edge = math.max(edge, rail_edge)
  elseif top < rail_bottom then
    edge = math.max(edge, rail_edge - (side - width) / 2)
  end
  edge = math.min(edge, frame.scene_core.x - side)
  local x = sw - edge - side
  local scale = side / Layout.SKILL_BUTTON_SIZE
  centered_square(frame.skill_button_disc, side, round4(Layout.SKILL_DISC_SIZE * scale))
  centered_square(frame.skill_button_icon, side, round4(Layout.SKILL_ICON_SIZE * scale))
  set_rect(frame.skill_button, x, top + height + gap, side, side)
  set_rect(frame.skill_button_caption, x + (side - width) / 2, top, width, height)
end

local function badge_grid(frame, top)
  local scale, card = frame.scale, frame.hud_card
  local gap = s4(GAP_SM, scale, Tokens.GRID)
  local columns, rows = Layout.HUD_BADGE_COLUMNS, Layout.HUD_BADGE_ROWS
  local width = floor4((card.w - (columns - 1) * gap) / columns)
  local line = s4(Tokens.FONT_SIZE.CAPTION + Tokens.GRID, scale, 20)
  local limit = frame.joystick.y
  if frame.is_portrait then limit = math.min(limit, frame.scene_core.y) end
  local room = floor4((limit - Layout.GAP - top - (rows - 1) * gap) / rows)
  if frame.tight_hud or room < line * 2 + Tokens.GRID * 3 then
    line = LayoutUtil.scaled_font(Tokens.FONT_SIZE.CAPTION, scale, Layout.MIN_FONT_SIZE)
  end
  local pad = frame.tight_hud and 0 or Tokens.GRID
  local icon = frame.tight_hud and 0 or math.max(Tokens.GRID, math.min(s4(32, scale, 16), room - line * 2 - pad * 2))
  local height = line * 2 + icon + pad * 2
  frame.badge_width, frame.badge_height, frame.badge_gap = width, height, gap
  set_rect(frame.hud_status, card.x, top, card.w, height * rows + (rows - 1) * gap)
  set_rect(frame.badge_icon, (width - icon) / 2, pad, icon, icon)
  set_rect(frame.badge_name, 0, pad + icon, width, line)
  set_rect(frame.badge_protection_name, 0, pad, width, icon + line)
  set_rect(frame.badge_time, 0, pad + icon + line, width, line)
end

local function persistent_info(frame)
  local scale, hud_x, hud_top = frame.scale, frame.content_left, frame.hud_top
  local gap = s4(Layout.GAP, scale, Tokens.GRID)
  local hud_w = frame.hud_card.w
  local core_h = frame.hud_pad * 2 + frame.hud_primary_height + frame.hud_row_gap + frame.hud_attribute_height
  set_rect(frame.hud_card, hud_x, hud_top, hud_w, core_h)
  badge_grid(frame, hud_top + core_h + (frame.tight_hud and Tokens.GRID or gap))

  local board = frame.leaderboard_toggle
  if not frame.is_portrait then board.w = math.max(board.w, battle_width(frame)) end
  board.x = frame.content_right - board.w
  set_rect(frame.shop_toggle, board.x - gap - board.w, board.y, board.w, board.h)
  local gmw = frame.narrow_hud and 64 or s4(Layout.GM_TOGGLE_WIDTH, scale, 72)
  local gmh = s4(Layout.GM_TOGGLE_HEIGHT, scale, Layout.GM_TOGGLE_MIN_HEIGHT)
  set_rect(frame.gm_toggle, Layout.rect_right(frame.hud_card) + gap, hud_top, gmw, gmh)
end

local function overlays(frame)
  local sw, scale, gap = frame.width, frame.scale, s4(Layout.GAP, frame.scale, Tokens.GRID)
  frame.modal_avail_height = frame.height - frame.modal_top - frame.bottom_margin
  ---@type number
  local left = frame.is_portrait and frame.content_left or Layout.rect_right(frame.gm_toggle) + gap
  local banner_right = frame.shop_toggle.x - gap
  local bw = math.max(1, math.min(floor4(banner_right - left), round4(420 * scale)))
  local bx = math.max(left, math.min(banner_right - bw, round4((sw - bw) * 0.5)))
  set_rect(frame.combat_banner, bx, frame.shop_toggle.y, bw, s4(48, scale, 36))
  local gm_x = math.max(frame.gm_toggle.x, Layout.rect_right(frame.joystick) + gap)
  local right = frame.is_portrait and frame.content_right or frame.leaderboard_toggle.x - gap
  local gm_w = s4(Layout.GM_WIDTH, scale, Layout.GM_MIN_WIDTH)
  local gm_h = math.min(floor4(frame.modal_avail_height), round4(Layout.GM_HEIGHT * scale))
  if frame.hud_top + gm_h + gap > frame.skill_button_caption.y then
    right = math.min(right, math.min(frame.skill_button.x, frame.skill_button_caption.x) - gap)
  end
  local avail = right - gm_x
  set_rect(frame.gm_drawer, gm_x, frame.hud_top, math.max(1, math.min(gm_w, avail)), gm_h)
end

function Layout.compute_into(sw, sh, frame)
  if not valid_resolution(sw) or not valid_resolution(sh) or type(frame) ~= "table" then return false end
  if sw == frame.width and sh == frame.height then return true end
  device_bounds(frame, sw, sh)
  native_controls(frame)
  protect_scene(frame)
  hand_controls(frame)
  persistent_info(frame)
  overlays(frame)
  return true
end

---模态面板外框：按可用安全区居中并钳制尺寸，写入独立输出矩形 out（不覆写 frame 字段）。
---@param frame ClientUiLayoutFrame
---@param design_width number
---@param design_height number
---@param out ClientUiRect
---@return ClientUiRect
function Layout.modal_frame(frame, design_width, design_height, out)
  local width = math.max(1, math.min(round4(design_width * frame.scale), frame.modal_avail_width))
  local height = math.max(1, math.min(round4(design_height * frame.scale), frame.modal_avail_height))
  local x = round4((frame.width - width) * 0.5)
  local y = frame.modal_top
  if frame.modal_avail_height > height then y = y + round4((frame.modal_avail_height - height) * 0.5) end
  return set_rect(out, x, y, width, height)
end

local function font(size, scale)
  return LayoutUtil.scaled_font(size, scale, Layout.MIN_FONT_SIZE)
end

function Layout.hud_stat(frame, index)
  local primary, pad, gap = index <= 2, frame.hud_pad, frame.hud_row_gap
  local columns, column = primary and 2 or 3, primary and index - 1 or index - 3
  local inner = frame.hud_card.w - pad * 2
  local step = floor4((inner + gap) / columns)
  local left = pad + column * step
  local right = column == columns - 1 and pad + inner or left + step - gap
  local top = primary and pad or pad + frame.hud_primary_height + gap
  local height = primary and frame.hud_primary_height or frame.hud_attribute_height
  local caption = font(Tokens.FONT_SIZE.CAPTION, frame.scale)
  local value = primary and font(Tokens.FONT_SIZE.HEADING, frame.scale) or caption
  local label = floor4(caption * (index == 2 and 3 or 2) + Tokens.GRID - 1)
  if primary and frame.narrow_hud then
    local line = (height - gap) / 2
    local y = pad + column * (line + gap)
    return pad, y, label, pad + label, inner - label, line, caption, value
  end
  if not primary and frame.narrow_hud then
    return left, top, right - left, left, right - left, height / 2, caption, caption, top + height / 2
  end
  return left, top, label, left + label, right - left - label, height, caption, value
end

function Layout.hud_badge(frame, index)
  local column = (index - 1) % Layout.HUD_BADGE_COLUMNS
  local row = math.floor((index - 1) / Layout.HUD_BADGE_COLUMNS)
  return column * (frame.badge_width + frame.badge_gap), row * (frame.badge_height + frame.badge_gap),
    frame.badge_width, frame.badge_height
end

function Layout.tab_left(grid, index)
  return grid.tab_start + (index - 1) * (grid.tab_w + grid.gap)
end

function Layout.row_top(start, step, index)
  return start + (index - 1) * step
end

function Layout.gm_grid(frame, grid, tabs, skills)
  local drawer, scale = frame.gm_drawer, frame.scale
  local caption = font(Tokens.FONT_SIZE.CAPTION, scale)
  local pad, gap = s4(12, scale, 4), s4(8, scale, 4)
  local inner = math.max(Tokens.GRID, floor4(drawer.w - pad * 2))
  local row_h, status_h = s4(40, scale, caption + 8), s4(32, scale, caption + 4)
  local step = row_h + gap
  local close_w = s4(96, scale, 48)
  grid.caption, grid.subtitle, grid.button = caption, font(Tokens.FONT_SIZE.SUBTITLE, scale), font(Tokens.FONT_SIZE.BUTTON, scale)
  grid.pad, grid.inner, grid.row_h = pad, inner, row_h
  grid.title_w, grid.close_x, grid.close_w = inner - close_w - gap, drawer.w - pad - close_w, close_w
  grid.status_y, grid.status_h = pad + step, status_h
  grid.tab_y, grid.tab_w = grid.status_y + status_h + gap, floor4((inner - gap * (tabs - 1)) / tabs)
  grid.tab_start, grid.segment_y, grid.skill_rows = pad, step * 2, math.ceil(skills / 2)
  grid.body_y = grid.tab_y + step
  grid.page_h = drawer.h - grid.body_y - pad
  grid.label_w, grid.value_w = s4(64, scale, 36), s4(56, scale, 32)
  grid.value_x = grid.label_w + gap
  grid.body_value_w = inner - grid.value_x
  grid.minus_x = grid.value_x + grid.value_w + gap
  grid.delta_w = math.min(round4(68 * scale), floor4((inner - grid.minus_x - gap) / 2))
  grid.plus_x = grid.minus_x + grid.delta_w + gap
  grid.third, grid.half = floor4((inner - gap * 2) / 3), floor4((inner - gap) / 2)
  grid.gap, grid.step = gap, step
end

function Layout.gm_cell(grid, index, columns, offset)
  local width = columns == 1 and grid.inner or (columns == 2 and grid.half or grid.third)
  local column = (index - 1) % columns
  return column * (width + grid.gap), (math.floor((index - 1) / columns) + offset) * grid.step, width, grid.row_h, grid.caption
end

local function center_modal(frame, rect, width, height)
  local top = frame.modal_top + round4(math.max(0, frame.modal_avail_height - height) * 0.5)
  return set_rect(rect, round4((frame.width - width) * 0.5), top, width, height)
end

function Layout.new_color_frame(count)
  local rect, cards, preview = Layout.new_rect, {}, {}
  for index = 1, count do cards[index] = rect() end
  for index = 1, 5 do preview[index] = rect() end
  return {
    panel = rect(), title = rect(), hint = rect(), status = rect(),
    cards = cards, swatch = rect(), button = rect(), preview = preview, eye = rect(),
  }
end

local function color_footer(out, pad, top, width, height, gap, scale)
  local head, body, step = s4(52, scale, 28), s4(40, scale, 24), s4(32, scale, 20)
  local tail = #out.preview - 1
  for index, part in ipairs(out.preview) do
    local size = index > tail and head or body
    local offset = index > tail and 0 or ((index % 3) - 1) * gap / 2
    set_rect(part, pad + (index - 1) * step, top + (height - size) / 2 + offset, size, size)
  end
  local eye = s4(12, scale, 8)
  set_rect(out.eye, head - eye - gap / 2, head / 2 - eye, eye, eye)
  local preview_width = tail * step + head
  set_rect(out.status, pad + preview_width + gap, top, width - preview_width - gap, height)
end

function Layout.color_grid(frame, out)
  local scale = frame.scale
  local pad = s4(32, scale, 16)
  local title = s4(52, scale, font(Tokens.FONT_SIZE.TITLE, scale) + 8)
  local caption = font(Tokens.FONT_SIZE.CAPTION, scale)
  local hint, status = s4(36, scale, caption + 6), s4(64, scale, 40)
  local gap, cell_gap, inset = s4(16, scale, 8), s4(12, scale, 8), s4(8, scale, 4)
  local width = math.min(floor4(frame.modal_avail_width), round4(1080 * scale))
  local inner = width - pad * 2
  local columns = frame.is_portrait and 3 or 4
  local rows = math.ceil(#out.cards / columns)
  local fixed = pad * 2 + title + hint + gap * 2 + status + (rows - 1) * cell_gap
  local cell_h = math.min(s4(76, scale, 48), math.max(48, floor4((frame.modal_avail_height - fixed) / rows)))
  local cell_w = floor4((inner - cell_gap * (columns - 1)) / columns)
  local height = fixed + rows * cell_h
  center_modal(frame, out.panel, width, height)
  set_rect(out.title, pad, pad, inner, title)
  set_rect(out.hint, pad, pad + title, inner, hint)
  color_footer(out, pad, height - pad - status, inner, status, gap, scale)
  local top = pad + title + hint + gap
  for index, card in ipairs(out.cards) do
    local column, row = (index - 1) % columns, math.floor((index - 1) / columns)
    set_rect(card, pad + column * (cell_w + cell_gap), top + row * (cell_h + cell_gap), cell_w, cell_h)
  end
  local inside = cell_h - inset * 2
  local size = math.max(20, math.min(round4(44 * scale), inside))
  local button_h = math.max(32, math.min(round4(48 * scale), inside))
  local button_x = inset + size + s4(8, scale, 4)
  set_rect(out.swatch, inset, (cell_h - size) / 2, size, size)
  set_rect(out.button, button_x, (cell_h - button_h) / 2, cell_w - inset - button_x, button_h)
end

local function battle_board(frame, rect, gap)
  local right, top = frame.content_right, frame.hud_top
  local width = battle_width(frame)
  local left, bottom = right - width, frame.height - frame.bottom_margin
  if frame.is_portrait then bottom = frame.scene_core.y + gap end
  local skill, caption = frame.skill_button, frame.skill_button_caption
  if Layout.rect_right(skill) > left then bottom = math.min(bottom, skill.y) end
  if Layout.rect_right(caption) > left then
    bottom = math.min(bottom, caption.y)
  end
  if Layout.rect_right(frame.joystick) > left then bottom = math.min(bottom, frame.joystick.y) end
  set_rect(rect, left, top, width, floor4(math.min(frame.height * BOARD_HEIGHT_RATIO, bottom - top - gap)))
end

function Layout.new_leaderboard_grid()
  local rect = Layout.new_rect
  local tabs, podium, cells = {}, {}, {}
  for index = 1, 4 do tabs[index] = rect() end
  for index = 1, 3 do
    podium[index] = rect()
    cells[index] = { rect(), rect(), rect() }
  end
  return {
    title_rect = rect(), close_rect = rect(), tab_rects = tabs,
    podium_rects = podium, podium_cells = cells,
    self_rect = rect(), self_rank_rect = rect(), self_value_rect = rect(),
    empty_rect = rect(), list_rect = rect(), content_rect = rect(),
    row_rank_rect = rect(), row_player_rect = rect(), row_value_rect = rect(),
  }
end

local function ensure_leaderboard_rects(grid)
  if grid.title_rect ~= nil then return end
  for key, value in pairs(Layout.new_leaderboard_grid()) do grid[key] = value end
end

function Layout.leaderboard_grid(frame, grid, rect, battle)
  local scale, gap = frame.scale, s4(8, frame.scale, 4)
  if battle then
    battle_board(frame, rect, gap)
  else
    Layout.modal_frame(frame, 1360, 808, rect)
  end
  board_chrome(grid, scale, rect.w, battle)
  ensure_leaderboard_rects(grid)
  local inner, small, pad = grid.inner, grid.sf, grid.left
  grid.self_value_w = grid.stack_self and (inner - gap * 2) or SELF_VALUE_CHARS * small
  grid.self_rank_w = grid.stack_self and grid.self_value_w or inner - gap * 2 - grid.self_value_w
  grid.rank_digits = math.floor(grid.self_rank_w / small) - RANK_PREFIX_CHARS
  grid.value_digits = math.floor(grid.self_value_w / small)
  grid.self_y = rect.h - pad - grid.self_h
  grid.podium_w = floor4((inner - gap * 2) / 3)
  grid.podium_h = math.min(s4(140, scale, small * 3 + gap), grid.self_y - grid.body_y - grid.rh - gap * 2)
  grid.battle = battle
  grid.rank_w = battle and RANK_DIGITS * small or small * 3
  grid.value_w = battle and inner or small * 6
  grid.player_w = inner - grid.rank_w - gap
  if grid.stack_player then grid.player_w = inner end
  if not battle then grid.player_w = grid.player_w - grid.value_w - gap end
  set_rect(grid.title_rect, grid.left, grid.left, grid.tf * 3, grid.th)
  set_rect(grid.close_rect, grid.left + inner - grid.close, grid.left, grid.close, grid.th)
  for index = 1, #grid.tab_rects do
    set_rect(grid.tab_rects[index], Layout.tab_left(grid, index), grid.tab_y, grid.tab_w, grid.th)
  end
  for index = 1, #grid.podium_rects do
    local offset = index == 1 and 0 or gap
    local column = index == 1 and 1 or (index == 2 and 0 or 2)
    local width, height = grid.podium_w, grid.podium_h - offset
    set_rect(grid.podium_rects[index], grid.left + column * (width + gap), grid.body_y + offset, width, height)
    local stripe = math.floor(height / 3)
    local cells = grid.podium_cells[index]
    set_rect(cells[1], 0, 0, width, stripe)
    set_rect(cells[2], 0, stripe, width, stripe)
    set_rect(cells[3], 0, stripe * 2, width, stripe)
  end
  local line = grid.stack_self and grid.self_h / 2 or grid.self_h
  set_rect(grid.self_rect, grid.left, grid.self_y, inner, grid.self_h)
  set_rect(grid.self_rank_rect, gap, 0, grid.self_rank_w, line)
  set_rect(grid.self_value_rect, inner - grid.self_value_w - gap, grid.self_h - line, grid.self_value_w, line)
  set_rect(grid.empty_rect, grid.left, grid.body_y, inner, grid.rh)
  local list_y = battle and grid.body_y or (grid.body_y + grid.podium_h + gap)
  grid.list_y, grid.list_h = list_y, grid.self_y - gap - list_y
  set_rect(grid.list_rect, grid.left, list_y, inner, grid.list_h)
end

function Layout.leaderboard_content(grid, count)
  set_rect(grid.content_rect, 0, 0, grid.inner, count * grid.rh)
  return grid.content_rect
end

function Layout.leaderboard_row(grid, index)
  local top = Layout.row_top(0, grid.rh, index)
  if grid.battle then
    local line = grid.sf
    set_rect(grid.row_rank_rect, 0, top, grid.rank_w, line)
    local player_top = grid.stack_player and top + line or top
    set_rect(grid.row_player_rect, grid.inner - grid.player_w, player_top, grid.player_w, line)
    set_rect(grid.row_value_rect, 0, player_top + line, grid.value_w, grid.wrap_value and line * 2 or line)
    return grid.row_rank_rect, grid.row_player_rect, grid.row_value_rect
  end
  set_rect(grid.row_rank_rect, 0, top, grid.rank_w, grid.rh)
  set_rect(grid.row_player_rect, grid.rank_w + grid.gap, top, grid.player_w, grid.rh)
  set_rect(grid.row_value_rect, grid.inner - grid.value_w, top, grid.value_w, grid.rh)
  return grid.row_rank_rect, grid.row_player_rect, grid.row_value_rect
end

---@class ClientReviveLayout
---@field viewport ClientUiLayoutFrame
---@field wrap_effect boolean
---@field title_font integer
---@field subtitle_font integer
---@field body_font integer
---@field caption_font integer
---@field mode_price_font integer
---@field mode_effect_font integer
---@field screen ClientUiRect
---@field countdown_card ClientUiRect
---@field countdown_caption ClientUiRect
---@field countdown_value ClientUiRect
---@field countdown_cause ClientUiRect
---@field countdown_effect ClientUiRect
---@field battle_box ClientUiRect
---@field battle boolean
---@field shop_title ClientUiRect
---@field shop_caption ClientUiRect
---@field shop_countdown ClientUiRect
---@field navigation ClientUiRect
---@field shop_card ClientUiRect
---@field shop_rows table<string, ClientUiRect>[]
---@field shop_digits integer[]
---@field mode_rows table<string, ClientUiRect>[]
---@field feedback_text ClientUiRect

---@param viewport ClientUiLayoutFrame?
---@return ClientReviveLayout
function Layout.new_revive_frame(viewport)
  local rect = Layout.new_rect
  local shop_rows, shop_digits, mode_rows = {}, {}, {}
  for i = 1, #ReviveConfig.SHOP_ROWS do
    shop_digits[i] = #tostring(ReviveConfig.SHOP_ROWS[i].default_price)
    shop_rows[i] = {
      name = rect(), price_icon = rect(), price = rect(), level = rect(), status = rect(), button = rect(),
    }
  end
  for i = 1, #ReviveConfig.MODE_ROWS do
    mode_rows[i] = {
      card = rect(), label = rect(), price_icon = rect(), price = rect(),
      effect = rect(), status = rect(), button = rect(),
    }
  end
  return {
    viewport = viewport or Layout.new_frame(), wrap_effect = false,
    title_font = 0, subtitle_font = 0, body_font = 0, caption_font = 0,
    mode_price_font = 0, mode_effect_font = 0,
    screen = rect(), battle_box = rect(), battle = false,
    countdown_card = rect(), countdown_caption = rect(), countdown_value = rect(),
    countdown_cause = rect(), countdown_effect = rect(),
    summary = {
      card = rect(), rules = rect(), auto_hint = rect(), score_caption = rect(), score = rect(),
      segments_caption = rect(), segments = rect(), skill_caption = rect(), skill = rect(),
    },
    shop_title = rect(), shop_card = rect(), shop_rows = shop_rows, shop_digits = shop_digits,
    shop_caption = rect(), shop_countdown = rect(), navigation = rect(),
    mode_rows = mode_rows, feedback_text = rect(),
  }
end

local MODE_CARD_HEIGHT = 228
local MODE_TITLE_HEIGHT = 40
local MODE_PRICE_HEIGHT = 28
local MODE_EFFECT_HEIGHT = 28
local FEEDBACK_HEIGHT = 32
local GAP_MD = 12
local GAP_LG = 16
local CARD_PAD = 12
local CARD_GAP = 4
local BUTTON_HEIGHT = 72
local MIN_BUTTON_HEIGHT = 44
local SHOP_BUTTON_WIDTH = 176
local NAV_WIDTH, NAV_HEIGHT = 360, 72
local DIGIT_WIDTH_EM = 0.6
local FEEDBACK_CLEARANCE = 64

local function battle_shop_row(out, index, digits)
  local row, card, size = out.shop_rows[index], out.shop_card, out.subtitle_font
  local height = math.floor(card.h / #out.shop_rows)
  local gap = Tokens.GRID
  local top = (index - 1) * height
  if out.viewport.is_portrait then
    local pad = floor4(size / 2)
    local button = size * 4
    local button_x = card.w - pad - button
    local level_x = button_x - gap - size * ReviveConfig.SHOP_LEVEL_CHARS
    local reading = level_x - pad - gap
    local wrap = digits + 1 > ReviveConfig.SHOP_LEVEL_CHARS
    local line = floor4(height / (wrap and 3 or 2))
    local price_x = wrap and pad or level_x
    local price_y = top + height - line
    set_rect(row.name, pad, top, reading, line)
    set_rect(row.status, pad, top + line, reading, line)
    set_rect(row.level, level_x, top, button_x - level_x, line)
    set_rect(row.price_icon, price_x, price_y + (line - size) / 2, size, size)
    set_rect(row.price, price_x + size, price_y, button_x - price_x - size, line)
    set_rect(row.button, button_x, top + pad, button, height - pad * 2)
    return
  end
  ---@type number
  local button = math.max(size * 3, floor4(card.w * 0.15))
  local available = card.w - button - gap * 2
  local needed = size * (ReviveConfig.SHOP_NAME_CHARS + ReviveConfig.SHOP_LEVEL_CHARS + 6 + digits)
  local pad = available >= needed + gap * 3 and gap or 0
  local button_x = card.w - pad - button
  -- 长报价按数字字宽收紧金额和等级两列，给名称和增量保留空间。
  local compact = available < needed
  local digit = compact and size * DIGIT_WIDTH_EM or size
  local amount = math.ceil(digit * digits)
  local icon_x = button_x - gap - amount - size
  local level_x = icon_x - gap - math.ceil(digit * ReviveConfig.SHOP_LEVEL_CHARS)
  local reading = level_x - pad * 2
  ---@type number
  local name = math.max(size * ReviveConfig.SHOP_NAME_CHARS, math.floor(reading * 4 / 9))
  set_rect(row.name, pad, top, name, height)
  set_rect(row.status, pad + name, top, reading - name, height)
  set_rect(row.level, level_x, top, icon_x - gap - level_x, height)
  set_rect(row.price_icon, icon_x, top + (height - size) / 2, size, size)
  set_rect(row.price, icon_x + size, top, amount, height)
  local inset = math.min(math.floor((height - size) / 2), math.floor(size / 3))
  set_rect(row.button, button_x, top + inset, button, height - inset * 2)
end

function Layout.compute_shop_row(out, index, digits)
  out.shop_digits[index] = digits
  if out.battle then return battle_shop_row(out, index, digits) end
  local scale, subtitle, grid = out.viewport.scale, out.subtitle_font, Tokens.GRID
  local pad, gap = s4(CARD_PAD, scale, grid * 2), s4(GAP_SM, scale, grid)
  local row, card = out.shop_rows[index], out.shop_card
  local height = floor4((card.h - pad * 2 + gap) / #out.shop_rows) - gap
  local top = pad + (index - 1) * (height + gap)
  local icon = round4(subtitle + grid)
  local button = round4(SHOP_BUTTON_WIDTH * scale)
  local amount = round4(subtitle * digits) + grid
  local level = round4(subtitle * ReviveConfig.SHOP_LEVEL_CHARS) + grid
  local button_x = card.w - pad - button
  local amount_x = button_x - gap - amount
  local icon_x = amount_x - gap - icon
  local level_x = icon_x - gap - level
  local reading = level_x - pad - gap * 2
  local min_name = round4(subtitle * ReviveConfig.SHOP_NAME_CHARS) + grid
  local min_effect = round4(out.body_font * ReviveConfig.SHOP_EFFECT_CHARS) + grid
  local name = math.max(min_name, math.min(round4(reading / 3), floor4(reading - min_effect)))
  set_rect(row.name, pad, top, name, height)
  set_rect(row.status, pad + name + gap, top, reading - name, height)
  set_rect(row.level, level_x, top, level, height)
  set_rect(row.price_icon, icon_x, top + (height - icon) * 0.5, icon, icon)
  set_rect(row.price, amount_x, top, amount, height)
  set_rect(row.button, button_x, top, button, height)
end

local function layout_shop(out, left, width, top, bottom, gap)
  local title = round4(out.title_font + Tokens.GRID)
  local countdown = round4(out.subtitle_font + Tokens.GRID)
  local caption_w = out.body_font * 7
  local value_w = out.subtitle_font * 5
  local caption_x = left + floor4((width - caption_w - value_w - gap) / 2)
  local countdown_y = top + title + gap
  local card_y = countdown_y + countdown + gap
  set_rect(out.shop_title, left, top, width, title)
  set_rect(out.shop_caption, caption_x, countdown_y, caption_w, countdown)
  set_rect(out.shop_countdown, caption_x + caption_w + gap, countdown_y, value_w, countdown)
  set_rect(out.shop_card, left, card_y, width, bottom - card_y)
  for index, digits in ipairs(out.shop_digits) do
    Layout.compute_shop_row(out, index, digits)
  end
end

local function layout_stat(caption, value, left, top, width, height)
  local split = floor4(width / 2)
  set_rect(caption, left, top, split, height)
  set_rect(value, left + split, top, width - split, height)
end

local function layout_loss(out, left, width, top, bottom, pad, gap, section_gap, mode_height)
  local grid, summary = Tokens.GRID, out.summary
  local title_h = round4(out.title_font + grid)
  local value_h = round4(out.subtitle_font + grid)
  local line_h = round4(out.body_font + grid)
  local required = title_h + value_h + line_h * 3 + pad * 4 + gap * 3 + section_gap * 2 + mode_height
  local extra = math.max(0, floor4((bottom - top - required) / 11))
  local inset = pad + extra
  local header_h = title_h + inset * 2
  local caption_w, timer_w = round4(out.title_font * 7) + grid, round4(out.title_font * 5) + grid
  local timer_x = width - pad - timer_w
  local caption_x = timer_x - gap - caption_w
  set_rect(out.countdown_card, left, top, width, header_h)
  set_rect(out.countdown_cause, pad, inset, caption_x - pad - gap, title_h)
  set_rect(out.countdown_caption, caption_x, inset, caption_w, title_h)
  set_rect(out.countdown_value, timer_x, inset, timer_w, title_h)

  local summary_y = top + header_h + section_gap
  local inner = width - pad * 2
  local column = floor4(inner / 3)
  local free_y = inset + value_h + gap + extra
  local rules_y = free_y + line_h + gap
  local summary_h = rules_y + line_h + inset
  set_rect(summary.card, left, summary_y, width, summary_h)
  layout_stat(summary.score_caption, summary.score, pad, inset, column, value_h)
  layout_stat(summary.segments_caption, summary.segments, pad + column, inset, column, value_h)
  layout_stat(summary.skill_caption, summary.skill, pad + column * 2, inset, inner - column * 2, value_h)
  set_rect(out.countdown_effect, pad, free_y, inner, line_h)
  set_rect(summary.rules, pad, rules_y, inner, line_h)
  set_rect(summary.auto_hint, left, bottom - line_h, width, line_h)
  return summary_y + summary_h + section_gap, bottom - line_h - gap
end

local function layout_battle_shop(out)
  local frame, gap = out.viewport, Tokens.GRID
  local width = floor4(frame.content_right - frame.width / 2)
  local top = Layout.rect_bottom(frame.shop_toggle) + gap
  local max_height = round4(720 * frame.scale * (frame.is_portrait and 2 or 1))
  local height = math.min(math.floor(frame.skill_button_caption.y - top - gap), max_height)
  local size = font(Tokens.FONT_SIZE.SUBTITLE, frame.scale)
  local pad = math.min(round4(width / 40), math.max(0, floor4((width - 360) / 2)))
  local tall = is_tall_portrait(frame)
  if tall then
    size = font(Tokens.FONT_SIZE.CAPTION, frame.scale * 2)
  elseif width - pad * 2 <= size * 20 + gap * 5 then
    size = font(Tokens.FONT_SIZE.BUTTON, frame.scale)
  end
  local header = math.min(frame.shop_toggle.h + pad, floor4(height / 4))
  if frame.is_portrait then
    header = math.max(header, round4(NAV_HEIGHT * frame.height / Layout.REFERENCE_HEIGHT) + gap * 2)
  end
  local close = size * 4
  out.title_font, out.subtitle_font = size, size
  out.body_font = font(tall and Tokens.FONT_SIZE.TITLE or Tokens.FONT_SIZE.BODY, frame.scale)
  set_rect(out.battle_box, frame.content_right - width, top, width, height)
  set_rect(out.navigation, width - close - pad - gap, gap, close, header - gap * 2)
  set_rect(out.shop_card, pad, header, width - pad * 2, height - header - pad * 2)
  set_rect(out.feedback_text, pad, 0, width - close - pad * 2 - gap * 2, header)
  for index, digits in ipairs(out.shop_digits) do Layout.compute_shop_row(out, index, digits) end
end

---@param sw number
---@param sh number
---@param out ClientReviveLayout
---@param battle boolean?
---@return boolean
function Layout.compute_revive_into(sw, sh, out, battle)
  local frame = out.viewport
  if not Layout.compute_into(sw, sh, frame) then return false end
  local scale = frame.scale
  local scaled_font = LayoutUtil.scaled_font
  set_rect(out.screen, 0, 0, sw, sh)
  out.battle = battle == true
  if out.battle then
    layout_battle_shop(out)
    return true
  end

  -- 复活界面内部文本映射整体上调一档受控字阶，严格取自 Tokens.FONT_SIZE 单一真源与 MIN_FONT_SIZE 下限。
  local min_font = Layout.MIN_FONT_SIZE
  local title_font = scaled_font(Tokens.FONT_SIZE.TITLE, scale, min_font)
  local subtitle_font = scaled_font(Tokens.FONT_SIZE.SUBTITLE, scale, min_font)
  local body_font = scaled_font(Tokens.FONT_SIZE.BODY, scale, min_font)
  local caption_font = scaled_font(Tokens.FONT_SIZE.CAPTION, scale, min_font)
  -- 高竖屏（如 450×800 相机对应 1920×3414 逻辑根）卡片高度富余，价格与效果取放大一档的受控字阶，
  -- 使付款前能清晰分辨「重置」与「保留」；其余画幅保持原字阶映射。
  local tall_portrait = is_tall_portrait(frame)
  local mode_price_font = tall_portrait and scaled_font(Tokens.FONT_SIZE.TITLE, scale * 2, min_font) or subtitle_font
  local mode_effect_font = tall_portrait and scaled_font(Tokens.FONT_SIZE.HEADING, scale * 2, min_font) or body_font

  out.title_font = title_font
  out.subtitle_font = subtitle_font
  out.body_font = body_font
  out.caption_font = caption_font
  out.mode_price_font = mode_price_font
  out.mode_effect_font = mode_effect_font

  local gap_sm = s4(GAP_SM, scale, 8)
  local gap_md = math.max(8, round4(GAP_MD * scale))
  local gap_lg = math.max(8, round4(GAP_LG * scale))
  local card_pad = math.max(8, round4(CARD_PAD * scale))
  local card_gap = math.max(4, round4(CARD_GAP * scale))

  local mode_title_h = math.max(round4(MODE_TITLE_HEIGHT * scale), round4(subtitle_font + 4))
  local mode_price_h = math.max(round4(MODE_PRICE_HEIGHT * scale), round4(mode_price_font + Tokens.GRID))
  local mode_effect_h = math.max(round4(MODE_EFFECT_HEIGHT * scale), round4(mode_effect_font + 4))
  local mode_status_h = mode_effect_h
  local action_scale = frame.is_portrait and math.max(scale, sh / Layout.REFERENCE_HEIGHT) or scale
  local button_h = math.max(MIN_BUTTON_HEIGHT, round4(BUTTON_HEIGHT * action_scale), round4(subtitle_font + 12))
  local mode_card_h = math.max(
    round4(MODE_CARD_HEIGHT * scale),
    card_pad * 2 + mode_title_h + mode_price_h + mode_effect_h + mode_status_h + button_h + card_gap * 4
  )
  local feedback_h = math.max(round4(FEEDBACK_HEIGHT * scale), round4(body_font + 4))
  -- 保留 modal_top 顶栏安全线，取消剩余高度二次垂直居中，内容自 modal_top 按 4px 栅格顶对齐。
  local content_top = frame.modal_top
  local feedback_y = floor4(sh - math.max(frame.bottom_margin, round4(FEEDBACK_CLEARANCE * scale)) - feedback_h)
  local nav_h, nav_w = round4(NAV_HEIGHT * action_scale), round4(NAV_WIDTH * scale)
  local nav_y = feedback_y - gap_sm - nav_h
  local content_bottom = nav_y - gap_lg
  set_rect(out.navigation, floor4((sw - nav_w) / 2), nav_y, nav_w, nav_h)
  local inner_w = math.max(1.0, frame.modal_avail_width)
  local content_x = (sw - inner_w) * 0.5
  layout_shop(out, content_x, inner_w, content_top, content_bottom, gap_sm)

  local mode_rows = out.mode_rows
  local mode_count = #mode_rows
  local base_mode_gap = gap_md
  local max_mode_card_w = math.floor((inner_w - base_mode_gap * (mode_count - 1)) / mode_count)
  local mode_card_w = math.max(Tokens.GRID, math.floor(max_mode_card_w / Tokens.GRID) * Tokens.GRID)
  local mode_gap = base_mode_gap
  if mode_count > 1 then
    local spare = inner_w - mode_card_w * mode_count
    mode_gap = math.max(base_mode_gap, math.floor(spare / (mode_count - 1) / Tokens.GRID) * Tokens.GRID)
  end
  local mode_inner_w = math.max(1, mode_card_w - card_pad * 2)
  local wrap_effect = ReviveConfig.MODE_EFFECT_CHARS * mode_effect_font > mode_inner_w
  if wrap_effect then
    mode_card_h = mode_card_h + mode_effect_h
    mode_effect_h = mode_effect_h * 2
  end
  local mode_y, mode_bottom = layout_loss(
    out, content_x, inner_w, content_top, content_bottom, card_pad, card_gap, gap_lg, mode_card_h
  )
  local inline = mode_y + mode_card_h > mode_bottom
  local mode_pad = inline and card_gap or card_pad
  if inline then
    mode_price_h = math.max(mode_price_h, mode_title_h)
    mode_card_h = mode_pad * 2 + mode_price_h + mode_effect_h + button_h + card_gap * 2
  end
  local spaces = inline and 4 or 6
  local spacing = math.max(0, floor4((mode_bottom - mode_y - mode_card_h) / spaces))
  mode_card_h = mode_card_h + spacing * spaces
  local vertical_pad, vertical_gap = mode_pad + spacing, card_gap + spacing
  local mode_card_x = content_x
  for i, def in ipairs(ReviveConfig.MODE_ROWS) do
    local row = assert(mode_rows[i])
    set_rect(row.card, mode_card_x, mode_y, mode_card_w, mode_card_h)
    local price_y = inline and vertical_pad or vertical_pad + mode_title_h + vertical_gap
    local digits_w = mode_price_font * #def.price_text
    local amount_w = round4(digits_w) + Tokens.GRID
    local icon_x = round4((mode_card_w - mode_price_h - card_gap - digits_w * DIGIT_WIDTH_EM) * 0.5)
    if inline then icon_x = mode_card_w - card_pad - amount_w - card_gap - mode_price_h end
    local label_w = inline and icon_x - card_pad - card_gap or mode_inner_w
    set_rect(row.label, card_pad, vertical_pad, label_w, mode_title_h)
    set_rect(row.price_icon, icon_x, price_y, mode_price_h, mode_price_h)
    set_rect(row.price, icon_x + mode_price_h + card_gap, price_y, amount_w, mode_price_h)
    local effect_y = price_y + mode_price_h + vertical_gap
    set_rect(row.effect, card_pad, effect_y, mode_inner_w, mode_effect_h)
    local status_y = effect_y + mode_effect_h + vertical_gap
    local mode_status_w = inline and round4(mode_inner_w / 3) or mode_inner_w
    set_rect(row.status, card_pad, status_y, mode_status_w, inline and button_h or mode_status_h)
    local button_y = inline and status_y or status_y + mode_status_h + vertical_gap
    local button_x = inline and card_pad + mode_status_w + card_gap or card_pad
    set_rect(row.button, button_x, button_y, mode_card_w - card_pad - button_x, button_h)
    mode_card_x = mode_card_x + mode_card_w + mode_gap
  end

  set_rect(out.feedback_text, content_x, feedback_y, inner_w, feedback_h)
  out.wrap_effect = wrap_effect
  return true
end

return Layout
