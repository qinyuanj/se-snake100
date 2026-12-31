-- 试玩自测公共辅助（Studio 专用，供 client/test/ui/*_playtest.lua 共用）。
---@type any
local RunService = game:GetService("RunService")
local Helpers = {}
if RunService == nil or not RunService:IsStudio() then return Helpers end

local Protocol = require("common.arena_messages.api").Protocol
local UiKit = require("client.arena_panels.api")
local Bootstrap = require("client.gate.api").Bootstrap
local TF = require("client.test.ui.ui_playtest_framework")

function Helpers.node(lk, name)
  if type(lk) == "table" then return assert(lk[name], "missing manual node " .. tostring(name)) end
  if type(lk) == "function" then return lk(name) end
  return TF.findNode(name)
end

function Helpers.parse_seconds(t) return type(t) == "string" and tonumber(t:match("(%d+%.?%d*)s")) or nil end

-- Studio 试玩下经公开门面为无操控试玩蛇续无敌，防止多步观察期间遇敌阵亡中断。
function Helpers.ensure_dev_immortal(sec)
  return RunService ~= nil and RunService:IsStudio() == true
    and Bootstrap.send_gm({ action = "immortal.on", value = sec or 120 }) or false
end

function Helpers.prop(obj, key)
  if obj == nil then return nil end
  local ok, v = pcall(function() return obj[key] end)
  if ok then return v end
end

function Helpers.text_has(name, needle)
  local n = TF.findNode(name)
  return n ~= nil and type(n.Text) == "string" and n.Text:find(needle, 1, true) ~= nil
end

function Helpers.node_int(name)
  local n = TF.findNode(name)
  return n ~= nil and type(n.Text) == "string" and tonumber(n.Text:match("^%s*(%d+)%s*$")) or nil
end

function Helpers.prefixed(p, list)
  local out = {}
  for i, s in ipairs(list) do out[i] = p .. "_" .. s end
  return out
end

function Helpers.log_node_geom(tag, node)
  if node == nil then return end
  local p, s = node.Position, node.Size
  print(string.format("[TEST:GEOM] node=%s pos=%s,%s size=%sx%s%s",
    tag, p.x, p.y, s.x, s.y, node.FontSize ~= nil and (" font=" .. tostring(node.FontSize)) or ""))
end

function Helpers.assert_font_min(r, name, node, min_size)
  r:assert(name .. "_font_ok", node ~= nil and type(node.FontSize) == "number" and node.FontSize >= (min_size or 12))
end

function Helpers.assert_text_fits(r, node)
  local widest = 0
  local service = assert(game:GetService("TextService"))
  local measure = assert(Helpers.prop(service, "GetTextSize"))
  assert(type(measure) == "function")
  for line in node.Text:gmatch("[^\n]+") do
    local size = assert(measure(service, line, node.FontSize, node.Font))
    r:assert(node.Name .. "_measured", size.x > 0 and size.y > 0)
    widest = math.max(widest, size.x)
  end
  local detail = string.format("node=%s text_width=%s box=%s font=%s", node.Name, widest, node.Size.x, node.FontSize)
  print("[TEST:GEOM] " .. detail)
  r:assert(node.Name .. "_width", widest > 0 and widest <= node.Size.x, detail)
end

function Helpers.assert_combat_safe(r, node, mirrored)
  local size = assert(TF.rootNode).Size
  local frame = UiKit.Layout.new_frame()
  if mirrored then frame.preferences.handedness = "left" end
  assert(UiKit.Layout.compute_into(size.x, size.y, frame))
  Helpers.assert_inside(r, node, nil, node.Name)
  local left, top = node.Position.x, size.y - node.Position.y - node.Size.y
  local center = frame.scene_core
  r:assert("scene_core_coverage", center.x <= size.x * 0.25 and center.x + center.w >= size.x * 0.75
    and center.y <= size.y * 0.2 and center.y + center.h >= size.y * 0.8)
  local zones = { "core_top_left", "core_top_right", "scene_core" }
  if node.Name == "right_joystick" then
    local joy = frame.joystick
    r:assert("mirrored_joystick_hitbox", left == joy.x and top == joy.y and node.Size.x == joy.w and node.Size.y == joy.h)
  else
    zones[#zones + 1] = "joystick"
  end
  for _, key in ipairs(zones) do
    local area = frame[key]
    r:assert(node.Name .. "_avoids_" .. key, left >= area.x + area.w or top >= area.y + area.h
      or left + node.Size.x <= area.x or top + node.Size.y <= area.y)
  end
end

function Helpers.node_ids()
  local ids = {}
  for _, item in ipairs(assert(TF.rootNode):GetDescendants()) do ids[assert(item.UnitId)] = true end
  return ids
end

function Helpers.assert_stable(r, before)
  local after = Helpers.node_ids()
  for id in pairs(after) do assert(before[id], "新增 UI 节点 " .. tostring(id)) end
  for id in pairs(before) do assert(after[id], "丢失 UI 节点 " .. tostring(id)) end
  r:assert("stable_node_ids", next(after) ~= nil)
end

local function rgb_near(cr, cg, cb, exp, tol)
  if exp == nil or type(cr) ~= "number" or type(cg) ~= "number" or type(cb) ~= "number" then return false end
  local er, eg, eb = exp.r or exp[1], exp.g or exp[2], exp.b or exp[3]
  if type(er) ~= "number" or type(eg) ~= "number" or type(eb) ~= "number" then return false end
  tol = tol or 2
  return math.abs(cr - er) <= tol and math.abs(cg - eg) <= tol and math.abs(cb - eb) <= tol
end

-- 比较 [0,255] EUI Color（或 RGB255 表）与 [0,255] 期望色。
function Helpers.color_near(c, exp, tol)
  if c == nil then return false end
  return rgb_near(c.r, c.g, c.b, exp, tol)
end

-- 比较归一化 [0,1] Color3（如 RenderUnit.ModelColor1）与 [0,255] 期望色。
function Helpers.color3_near(c, exp, tol)
  if c == nil or type(c.r) ~= "number" or type(c.g) ~= "number" or type(c.b) ~= "number" then return false end
  return rgb_near(c.r * 255, c.g * 255, c.b * 255, exp, tol)
end

function Helpers.core_gui_enabled(name)
  if game == nil or type(game.GetService) ~= "function" then return nil end
  ---@type boolean, any
  local sg_ok, starter_gui = pcall(game.GetService, game, "StarterGui")
  if not sg_ok or starter_gui == nil or type(starter_gui.GetCoreGuiEnabled) ~= "function" then
    return nil
  end
  ---@type any
  local enums = _G.Enums
  local gui_type = enums and enums.CoreGuiType and enums.CoreGuiType[name]
  if gui_type == nil then return nil end
  local ok, val = pcall(starter_gui.GetCoreGuiEnabled, starter_gui, gui_type)
  if ok then return val end
  return nil
end

-- 实机 GetDescendants 每次返回新包装表，以稳定 UnitId 差集隔离手动实例节点。
function Helpers.open_manual_panel(r, create_fn, tag)
  local root, before, by_name = assert(TF.rootNode, "TF.rootNode unavailable"), {}, {}
  local prev = root:GetDescendants()
  for _, n in ipairs(assert(type(prev) == "table" and prev, "GetDescendants must return table")) do
    before[assert(n.UnitId, "EUI node missing UnitId")] = true
  end
  local panel = create_fn()
  r:assertNotNil(tag .. "_created", panel)
  local after = root:GetDescendants()
  for _, n in ipairs(assert(type(after) == "table" and after, "GetDescendants must return table")) do
    local uid = assert(n.UnitId, "EUI node missing UnitId")
    if before[uid] == nil and type(n.Name) == "string" then by_name[n.Name] = n end
  end
  return assert(panel, tag .. " returned nil"), by_name
end

-- 沿父链检查整条 EUI 可见链（止于 rootNode，上限 64 层），避免父隐藏而子节点残留 Visible=true 误判。
-- SE SDK 10.0.404 中 EUIRootNode.Parent 为 World（无 Visible 字段），故到达 rootNode 即停止。
function Helpers.node_visible(name)
  local cur, guard = TF.findNode(name), 0
  if cur == nil then return false end
  local root = TF.rootNode
  local root_uid = Helpers.prop(root, "UnitId")
  while cur ~= nil and guard < 64 do
    if Helpers.prop(cur, "Visible") ~= true then return false end
    if cur == root or (root_uid ~= nil and Helpers.prop(cur, "UnitId") == root_uid) then return true end
    cur, guard = Helpers.prop(cur, "Parent"), guard + 1
  end
  return cur == nil
end

function Helpers.assert_inside(r, child, parent, name)
  r:assertNotNil(name .. "_exists", child)
  if child == nil then return end
  local p, s, ps = child.Position, child.Size, (parent or assert(TF.rootNode, "TF.rootNode unavailable")).Size
  r:assert(name .. "_inside", p.x >= -1 and p.y >= -1 and p.x + s.x <= ps.x + 1 and p.y + s.y <= ps.y + 1)
end

function Helpers.assert_inside_all(r, parent, lk, prefix, names)
  local head = (prefix and prefix ~= "") and (prefix .. "_") or ""
  for _, name in ipairs(names) do Helpers.assert_inside(r, Helpers.node(lk, name), parent, head .. name) end
end

function Helpers.assert_box(r, bg, card_name, lk, children, prefix)
  local card = Helpers.node(lk, card_name)
  Helpers.assert_inside(r, card, bg, ((prefix and prefix ~= "") and (prefix .. "_") or "") .. card_name)
  Helpers.assert_inside_all(r, card or bg, lk, prefix, children)
end

function Helpers.assert_visible_all(r, prefix, lk, names, min_font)
  local head = (prefix and prefix ~= "") and (prefix .. "_") or ""
  for _, name in ipairs(names) do
    local node = Helpers.node(lk, name)
    r:assertVisible(head .. name .. "_visible", node)
    if min_font ~= nil then Helpers.assert_font_min(r, head .. name, node, min_font) end
  end
end

-- 按 ui_layout.lua 的 CoreGui 顶/底/左右模态安全带断言底板几何（EUI 原点在左下角）。
function Helpers.assert_modal_safe_area(r, bg, name)
  local rs = assert(TF.rootNode, "TF.rootNode unavailable").Size
  local dev, f = assert(TF.euiManager, "TF.euiManager unavailable"):GetDeviceResolution(), UiKit.Layout.new_frame()
  local p, s, top_y = bg.Position, bg.Size, rs.y - (bg.Position.y + bg.Size.y)
  r:assert(name .. "_safe_area", UiKit.Layout.compute_into(rs.x, rs.y, f) == true
    and p.x >= f.margin - 1 and p.x + s.x <= rs.x - f.margin + 1
    and top_y >= f.modal_top - 1 and p.y >= f.bottom_margin - 1)
  print(string.format("[TEST:GEOM] %s res=%sx%s root=%sx%s rect=%s,%s %sx%s top=%s safe=%s/%s/%s",
    name, dev.x, dev.y, rs.x, rs.y, p.x, p.y, s.x, s.y, top_y, f.modal_top, f.bottom_margin, f.margin))
  return f, rs, dev
end

function Helpers.find_local_snake()
  local view = Bootstrap.view()
  if type(view) ~= "table" or type(view.snakes) ~= "table" then return nil, view end
  for _, s in ipairs(view.snakes) do
    if s.entity_id == view.local_entity_id and s.kind == Protocol.ENTITY_KINDS.PLAYER then return s, view end
  end
  return nil, view
end

function Helpers.click_all(r, names) for _, name in ipairs(names) do TF.safeClick(r, name) end end

function Helpers.click_step(name, target, delay)
  return { name = name, delay = delay or 0.2, fn = function(r)
    if type(target) == "function" then return TF.dispatchClick(target()) end
    TF.safeClick(r, target)
  end }
end

function Helpers.enter_arena_steps(click_delay, wait_delay, opts, tail_steps)
  opts = opts or {}
  local steps = {
    TF.scene(opts.scene or "选色入场"),
    Helpers.click_step("select_color", "color_" .. tostring(opts.color_index or 3) .. "_card", click_delay),
    { name = "wait_enter", delay = wait_delay, fn = function(r)
      if opts.immortal then Helpers.ensure_dev_immortal(opts.immortal) end
      if opts.require_gm then r:assert("gm_enabled_in_studio", RunService ~= nil and RunService:IsStudio() == true) end
      if opts.check_hidden then r:assertHidden(opts.check_hidden .. "_hidden", TF.findNode(opts.check_hidden)) end
      Helpers.assert_visible_all(r, "", nil, opts.check_nodes or { "hud_card_bg" })
      if opts.check_snake then r:assertNotNil("local_snake_present_on_enter", Helpers.find_local_snake()) end
    end },
  }
  for _, step in ipairs(tail_steps or {}) do steps[#steps + 1] = step end
  return steps
end

return Helpers
