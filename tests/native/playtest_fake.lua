-- 实机编排离线测试共享的假 editor-cli 与外部指针驱动器：只模拟外部命令与宿主沙箱，不访问真实编辑器。
local dkjson = require("dkjson")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local GoodsCatalog = require("tests.support.server_gate_harness").GoodsCatalog

local M = {}

-- 商品条目直接派生自单一真源列表，测试夹具不再维护第二份 RawId 字面量表。
local GOODS_FIXTURE = GoodsCatalog.list()
M.GOODS_FIXTURE = GOODS_FIXTURE


local function copy_value(value)
  if type(value) ~= "table" then return value end
  local out = {}
  for k, v in pairs(value) do out[k] = copy_value(v) end
  return out
end

local function has_arg(argv, expected)
  for _, value in ipairs(argv) do
    if value == expected then return true end
  end
  return false
end
M.has_arg = has_arg

local function arg_value(argv, flag)
  for index, value in ipairs(argv) do
    if value == flag then return argv[index + 1] end
  end
  return nil
end
M.arg_value = arg_value

local function default_goods()
  local goods = {}
  for _, entry in ipairs(GOODS_FIXTURE) do
    goods[entry.raw_id] = { RawId = entry.raw_id, IsForSale = true, BatchLimit = 1, Name = entry.product }
  end
  return goods
end
M.default_goods = default_goods

local function sandbox_require(bootstrap)
  return function(name)
    if name == "common.arena_rules.api" then
      return { DevConfig = { GM_CHANNEL = "snake_gm_dev" }, Config = Kernel.Config }
    end
    if name == "common.arena_messages.api" then
      return { Protocol = Protocol }
    end
    if name == "client.gate.api" then
      return { Bootstrap = bootstrap, Input = {} }
    end
    if name == "server.gate.goods_catalog" then
      return GoodsCatalog
    end
    error("探针意外 require: " .. tostring(name))
  end
end

local function be_u32(n)
  n = math.floor(n or 0)
  return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256,
    math.floor(n / 256) % 256, n % 256)
end

local function clamp(v, lo, hi)
  return math.max(lo, math.min(hi, v))
end

function M.make(state)
  state = state or {}
  if state.server_studio == nil then state.server_studio = true end
  if state.client_studio == nil then state.client_studio = state.server_studio end
  local prod = {
    score = state.initial_score or 120,
    heading = state.initial_heading or 0.4,
    held_skill = nil,
    golden_ticks = 0,
  }
  local goods = state.goods or default_goods()
  local calls = {
    argv = {}, exec = {}, sleeps = {}, logs = {}, status = 0, traces = {},
    greps = {}, screenshots = {}, directions = {}, remote_fires = {},
    files = {}, dirs = {}, shot_files = {}, goods_queries = {},
    pointer_calls = {}, pointer_events = {}, gm_actions = {}, removed = {},
    prompt_calls = 0, get_goods_calls = 0, forged_applied = 0, stops = 0, plays = 0,
    message_listeners = {}, gm_inject_emitted = 0,
  }
  local ticks = state.ticks or { 10, 12 }
  local tick_reads = 0
  local view_calls = 0
  local initial_snake = state.has_local_snake
  if initial_snake == nil then initial_snake = state.initial_pointer_mode ~= "SelectColor" end
  local prod_state = {
    score = prod.score, heading = prod.heading,
    has_snake = initial_snake,
    mode = state.initial_pointer_mode or "SelectColor",
    joy_vec_x = 0, joy_vec_y = 0, joy_len = 0, revive_remaining = 0, revive_total = state.revive_ticks or 2,
    color_index = 3, pointer_held = false,
    x_m = state.pointer_x_m or 2, y_m = state.pointer_y_m or 3,
  }
  if state.has_local_snake ~= false and state.initial_pointer_mode == "HUD" then
    prod_state.mode = "HUD"
  end

  local view_w, view_h = state.view_width or 1166, state.view_height or 874
  local root_w, root_h = 1920, math.floor(1920 * view_h / view_w + 0.5)
  local use_dynamic_play = state.statuses == nil and state.ready_status == nil
  local sim_in_game = state.initial_status and state.initial_status.in_game_runtime == true or false
  local sim_editor_state = (state.initial_status and state.initial_status.editor_state)
    or (sim_in_game and "playing" or "idle")
  local sim_session = (state.initial_status and state.initial_status.play_session) or "ps-0"
  local session_counter = tonumber(tostring(sim_session):match("(%d+)$")) or 0

  local message_listeners = {}
  local function emit_to_client(message)
    for _, entry in ipairs(message_listeners) do
      if not entry.disposed then pcall(entry.fn, message) end
    end
  end

  local input_node = {}
  input_node.advance = function() return true end
  input_node.select_color = function(self_or_idx, maybe_idx)
    local idx = type(self_or_idx) == "number" and self_or_idx or maybe_idx
    prod_state.has_snake = true
    prod_state.color_index = idx
    prod_state.mode = "HUD"
    return true
  end
  local rate_limit_budget = state.rate_limit_once and 1 or 0
  input_node.set_direction = function(self_or_x, a, b)
    local dx, dy
    if type(self_or_x) == "number" then dx, dy = self_or_x, a else dx, dy = a, b end
    calls.directions[#calls.directions + 1] = { dx = dx, dy = dy }
    if state.normal_turn_works == false or rate_limit_budget > 0 then
      if rate_limit_budget > 0 then rate_limit_budget = rate_limit_budget - 1 end
      return false, "rate_limited"
    end
    if state.direction_noop ~= true and type(dx) == "number" and type(dy) == "number" then
      local target = math.atan(dy, dx)
      local frac = state.turn_converge_fraction or 1
      if frac == 1 then
        prod_state.heading = target
      else
        local diff = target - prod_state.heading
        while diff > math.pi do diff = diff - 2 * math.pi end
        while diff < -math.pi do diff = diff + 2 * math.pi end
        prod_state.heading = prod_state.heading + diff * frac
      end
    end
    return true
  end

  local ui_root = {
    Name = "root", Position = { x = 0, y = 0 }, Size = { x = root_w, y = root_h },
    Anchor = { x = 0, y = 0 }, Visible = true,
  }
  local node_by_name = {}
  local function make_node(name, x, y, w, h, parent)
    local n = {
      Name = name, Position = { x = x, y = y }, Size = { x = w, y = h },
      Anchor = { x = 0, y = 0 }, Visible = true, TouchEnabled = true, Parent = parent or ui_root,
    }
    node_by_name[name] = n
    return n
  end
  make_node("color_modal_bg", 500, 250, 900, 580)
  local color = state.pointer_button or {}
  local button = make_node("color_3_button", color.x or 420, color.y or 380, color.w or 140, color.h or 56)
  make_node("color_1_button", 560, 380, 140, 56)
  make_node("hud_card_bg", 24, 780, 240, 280)
  make_node("btn_toggle_leaderboard", 1600, 820, 96, 56)
  make_node("leaderboard_close", 1720, 820, 96, 56)
  for _, name in ipairs({ "skill_cast_badge", "skill_cast_button", "leaderboard_self", "color_open_shop_button",
    "revive_shop_back_button", "revive_summary_card", "revive_open_shop_button", "btn_open_shop" }) do
    if name ~= state.missing_node then make_node(name, 100, 100, 100, 40) end
  end
  make_node("revive_root", 0, 0, root_w, root_h)
  make_node("revive_modal_bg", 0, 0, root_w, root_h)

  local core_gui_enabled = { [1] = prod_state.mode == "HUD" }
  local last_synced_mode = prod_state.mode
  local function sync_joystick_enabled()
    if prod_state.mode ~= last_synced_mode then
      last_synced_mode = prod_state.mode
      core_gui_enabled[1] = prod_state.mode == "HUD"
    end
  end

  local function refresh_nodes()
    sync_joystick_enabled()
    root_w = 1920
    root_h = math.floor(1920 * view_h / view_w + 0.5)
    ui_root.Size.x, ui_root.Size.y = root_w, root_h
    node_by_name.revive_root.Size.x, node_by_name.revive_root.Size.y = root_w, root_h
    node_by_name.revive_modal_bg.Size.x, node_by_name.revive_modal_bg.Size.y = root_w, root_h
    local hud_visible = prod_state.mode == "HUD"
    local color_visible = prod_state.mode == "SelectColor"
    local revive_visible = prod_state.mode == "ReviveWaiting"
    node_by_name.color_modal_bg.Visible = color_visible
    for _, name in ipairs({ "color_3_button", "color_1_button" }) do
      node_by_name[name].Visible = color_visible
      node_by_name[name].TouchEnabled = color_visible
    end
    node_by_name.hud_card_bg.Visible = hud_visible
    node_by_name.btn_toggle_leaderboard.Visible = hud_visible and not prod_state.board
    node_by_name.leaderboard_close.Visible = prod_state.board == true
    node_by_name.leaderboard_self.Visible = prod_state.board == true
    if node_by_name.btn_open_shop then node_by_name.btn_open_shop.Visible = hud_visible end
    if node_by_name.revive_shop_back_button then node_by_name.revive_shop_back_button.Visible = prod_state.shop == true end
    node_by_name.skill_cast_button.Visible = prod_state.held_skill ~= nil
    node_by_name.revive_root.Visible = revive_visible
    node_by_name.revive_modal_bg.Visible = revive_visible
  end

  ui_root.GetDescendants = function()
    refresh_nodes()
    if state.ui_disposed then return { { Name = "画布0" }, { Name = "" }, { Name = "结算画布（退出前展示）" } } end
    local seen, out = {}, {}
    for _, n in ipairs(state.ui_nodes or {}) do
      seen[n.Name] = true
      out[#out + 1] = n
    end
    if not state.empty_ui_root then
      for name, n in pairs(node_by_name) do
        if not seen[name] then out[#out + 1] = n end
      end
    end
    table.sort(out, function(a, b) return tostring(a.Name) < tostring(b.Name) end)
    return out
  end
  ui_root.GetChildren = function() return ui_root.GetDescendants() end
  ui_root.FindFirstChild = function(_, name)
    for _, n in ipairs(state.ui_nodes or {}) do
      if n.Name == name then return n end
    end
    return node_by_name[name]
  end
  ui_root.Parent = nil

  local commodity_service = {}
  function commodity_service:GetGoodsInfo(raw_id)
    calls.goods_queries[#calls.goods_queries + 1] = raw_id
    if state.goods_query_error and state.goods_query_error[raw_id] then
      error(state.goods_query_error[raw_id])
    end
    return copy_value(goods[raw_id])
  end
  function commodity_service:GetGoods()
    calls.get_goods_calls = calls.get_goods_calls + 1
    error("禁止调用 GetGoods 全量接口")
  end
  function commodity_service:ShowGoodsPurchasePanel()
    calls.prompt_calls = calls.prompt_calls + 1
    error("禁止唤起支付面板")
  end

  local game_view_service = { ratio = "Ratio4X3" }
  function game_view_service:SetViewRatio(ratio)
    if state.viewport_fail then error("GameViewService 设置画幅失败") end
    self.ratio = type(ratio) == "table" and (ratio.Name or ratio.name) or tostring(ratio)
    self.ratio = tostring(self.ratio):gsub("^Enums%.GameViewRatio%.", "")
    if self.ratio:find("Ratio4X3", 1, true) then
      self.ratio = "Ratio4X3"
      view_w, view_h = state.preset_width or 1166, state.preset_height or 874
    else
      self.ratio = "Free"
    end
    return true
  end
  function game_view_service:SetViewSize(w, h)
    if state.viewport_fail or state.viewport_resize_fail then error("SetViewSize 失败") end
    view_w, view_h = w, h
    self.ratio = "Free"
    return true
  end
  function game_view_service:GetViewRatio() return self.ratio end
  function game_view_service:GetViewSize() return { Width = view_w, Height = view_h } end

  local camera_service = { ViewportSize = { x = view_w, y = view_h } }
  local current_camera = {
    ViewportSize = { x = view_w, y = view_h },
    CFrame = {
      RightVector = { x = -1, y = 0, z = 0 },
      LookVector = { x = 0, y = -0.5, z = -0.866 },
    },
  }
  if state.camera_basis then
    local cb = state.camera_basis
    current_camera.CFrame.RightVector = { x = cb.right_x, y = 0, z = cb.right_z }
    current_camera.CFrame.LookVector = { x = cb.look_x, y = 0, z = cb.look_z }
  end
  local eui_manager = {
    GetRootNode = function() refresh_nodes(); return ui_root end,
    GetDeviceResolution = function()
      refresh_nodes()
      return { x = root_w, y = root_h }
    end,
  }
  local function gm_container_children()
    if state.dev_channel_node_exists then return { { Name = Kernel.DevConfig.GM_CHANNEL or "snake_gm_dev" } } end
    return {}
  end
  local gm_container = {
    GetChildren = function() return gm_container_children() end,
    FindFirstChild = function(_, name)
      for _, child in ipairs(gm_container_children()) do
        if child.Name == name then return child end
      end
      return nil
    end,
  }
  local starter_gui = {}
  function starter_gui:GetCoreGuiEnabled(gui_type)
    sync_joystick_enabled()
    return core_gui_enabled[gui_type] == true
  end
  function starter_gui:SetCoreGuiEnabled(gui_type, enabled)
    sync_joystick_enabled()
    core_gui_enabled[gui_type] = enabled == true
    if gui_type == 1 and enabled ~= true then
      prod_state.joy_vec_x, prod_state.joy_vec_y, prod_state.joy_len = 0, 0, 0
    end
  end

  local user_input_service = {}
  function user_input_service:GetJoystickMoveVector()
    return { x = prod_state.joy_vec_x, y = prod_state.joy_vec_y }
  end
  function user_input_service:GetJoystickMoveLength()
    return prod_state.joy_len
  end
  if color.world then
    function ui_root:GetWorldPosition() return self.Position end
    function button:GetWorldPosition() return color.world end
    function button:ConvertToWorldPosition(point)
      return { x = color.world.x + point.x, y = color.world.y + point.y }
    end
    function user_input_service:ConvertUIToScreenPosition(point)
      return { x = point.x * view_w / root_w, y = (root_h - point.y) * view_h / root_h }
    end
  end

  local function make_game(platform)
    local is_studio = state.client_studio
    if platform == "server" then is_studio = state.server_studio end
    local run_service = {
      IsStudio = function()
        return is_studio
      end,
    }
    return {
      GetService = function(_, service_name)
        if service_name == "RunService" then return run_service end
      if service_name == "ReplicatedStorage" or service_name == "ReplicatedFirst" or service_name == "ServerStorage" then
        return gm_container
      end
      if service_name == "CommodityService" then return commodity_service end
      if service_name == "GameViewService" then return game_view_service end
      if service_name == "StarterGui" then return starter_gui end
      if service_name == "UserInputService" then return user_input_service end
      if service_name == "CameraService" then
        camera_service.ViewportSize.x, camera_service.ViewportSize.y = view_w, view_h
        return camera_service
      end
      if service_name == "World" then
        current_camera.ViewportSize.x, current_camera.ViewportSize.y = view_w, view_h
        return { CurrentCamera = current_camera, GetChildren = function() return {} end }
      end
      if service_name == "Players" then
        return { LocalPlayer = { PlayerGui = { EuiManager = eui_manager } } }
      end
      error("探针意外服务: " .. tostring(service_name))
    end,
  }
  end

  local bootstrap = {}
  bootstrap.dispose = function()
    state.ui_disposed = not state.leaked_ui
    return true
  end
  bootstrap.on_message = function(fn)
    local entry = { fn = fn, disposed = false }
    message_listeners[#message_listeners + 1] = entry
    calls.message_listeners[#calls.message_listeners + 1] = entry
    local handle = { disposed = false }
    handle.dispose = function()
      entry.disposed = true
      handle.disposed = true
    end
    return handle
  end
  bootstrap.view = function()
    view_calls = view_calls + 1
    if state.view_missing then return nil end
    if view_calls <= (state.mount_failures or 0) then return nil end
    if prod_state.mode == "ReviveWaiting" and prod_state.revive_remaining > 0 then
      prod_state.revive_remaining = prod_state.revive_remaining - 1
      if prod_state.revive_remaining == 0 and not state.pointer_auto_revive_noop then
        prod_state.has_snake = true
        prod_state.mode = "HUD"
        prod_state.x_m = state.revive_x_m or prod_state.x_m
        prod_state.y_m = state.revive_y_m or prod_state.y_m
        prod_state.golden_ticks = 0
        prod_state.revived_once = true
      end
    end
    local snakes = {}
    if prod_state.has_snake then
      snakes[1] = {
        entity_id = 101, kind = "player", account_id = "acc-local", color_index = prod_state.color_index or 3,
        x_m = prod_state.x_m, y_m = prod_state.y_m, heading_rad = prod_state.heading, score = prod_state.score,
        held_skill = prod_state.held_skill, attributes = { speed_tier = 1, size_tier = 1, magnet_tier = 1 },
        buffs = { golden_bell_ticks = prod_state.golden_ticks }, segments = {},
      }
    end
    local modes = prod_state.revive_remaining <= 0 and { "free", "paradise_coin", "keep_revive" } or {}
    local local_player = { entity_id = 101, account_id = "acc-local" }
    if prod_state.mode == "ReviveWaiting" then
      local_player.revive = {
        remaining_ticks = prod_state.revive_remaining,
        total_ticks = prod_state.revive_total,
        death_x_m = 2,
        death_y_m = 3,
        available_modes = modes,
      }
    end
    local view_table = {
      local_entity_id = prod_state.has_snake and 101 or nil, snakes = snakes,
      local_player = local_player,
    }
    return setmetatable(view_table, {
      __index = function(_, key)
        if key == "latest_tick" then
          tick_reads = tick_reads + 1
          return ticks[math.min(tick_reads, #ticks)]
        end
        return nil
      end,
    })
  end
  bootstrap.input = function()
    if view_calls <= (state.mount_failures or 0) then return nil end
    if state.input_missing then return nil end
    return input_node
  end
  bootstrap.send_gm = function(fields)
    calls.last_send_gm = fields
    calls.gm_actions[#calls.gm_actions + 1] = copy_value(fields)
    if state.send_gm_ok ~= nil then
      if state.send_gm_ok then return true end
      return false, state.send_gm_err or "gm_disabled"
    end
    if state.client_studio ~= true then return false, "gm_disabled" end
    if type(fields) == "table" and fields.action == "score.set" then
      prod_state.score = fields.value or prod_state.score
    elseif type(fields) == "table" and fields.action == "immortal.on" then
      if state.immortal_gm_fail then return false, "gm_immortal_failed" end
      if state.revive_immortal_gm_fail and prod_state.revived_once then return false, "revive_immortal_failed" end
      prod_state.golden_ticks = math.floor((fields.value or 120) * 30)
    elseif type(fields) == "table" and fields.action == "skill.grant" then
      prod_state.held_skill = fields.skill
    elseif type(fields) == "table" and fields.action == "quick.kill" and not state.pointer_kill_noop then
      prod_state.has_snake = false
      prod_state.mode = "ReviveWaiting"
      prod_state.joy_vec_x, prod_state.joy_vec_y, prod_state.joy_len = 0, 0, 0
      prod_state.revive_remaining = state.revive_ticks or 2
      prod_state.revive_total = prod_state.revive_remaining
    end
    return true
  end

  -- 与 server/gate/host.lua 对齐：主通道 is_gm=false 直接丢弃 GM_COMMAND；开发通道仅在注册监听时按白名单字段执行并回发 GM_INJECT。
  local GM_ALLOWED = {
    action = true, target_id = true, x_m = true, y_m = true,
    pickup_kind = true, skill = true, value = true, text = true,
    type = true, seq = true, version = true, channel = true, request_id = true,
  }
  local function apply_server_gm(message)
    for key, _ in pairs(message) do
      if not GM_ALLOWED[key] then return false end
    end
    local action = message.action
    if type(action) ~= "string" or not action:match("^[A-Za-z0-9_%.-]+$") then return false end
    if action == "score.add" or action == "score.delta" then
      if type(message.value) ~= "number" then return false end
      prod_state.score = prod_state.score + message.value
    elseif action == "score.set" then
      if type(message.value) ~= "number" then return false end
      prod_state.score = message.value
    elseif action == "immortal.on" then
      prod_state.golden_ticks = math.floor((message.value or 10) * 30)
    else
      return false
    end
    calls.forged_applied = calls.forged_applied + 1
    return true
  end
  local function emit_gm_inject(text)
    calls.gm_inject_emitted = calls.gm_inject_emitted + 1
    emit_to_client({
      type = Protocol.MESSAGE_TYPES.EVENT,
      channel = Protocol.CHANNELS.EVENT,
      events = { { event_type = Protocol.EVENT_TYPES.GM_INJECT, text = text or "gm" } },
    })
  end

  local remote_event = {
    New = function(channel_name)
      if channel_name == Protocol.CHANNELS.COMMAND and state.remote_new_fail_main then
        error("客户端主通道 RemoteEvent.New 失败")
      end
      local remote = { channel_name = channel_name, destroyed = false }
      remote.FireServer = function(_, payload)
        calls.remote_fires[#calls.remote_fires + 1] = { name = channel_name, payload = payload }
        local on_main = channel_name == Protocol.CHANNELS.COMMAND
        if not on_main then
          if state.dev_fire_generic_error then error("remote fire permission/internal failure") end
          if state.dev_fire_unregistered_error then error("channel not registered: snake_gm_dev") end
        end
        local decoded_ok, decoded = pcall(Protocol.decode_payload, payload)
        local message = (decoded_ok and type(decoded) == "table") and decoded or nil
        local dev_registered = state.server_studio == true
        if state.dev_channel_registered ~= nil then dev_registered = state.dev_channel_registered end
        local mode = state.accept_forged_on or (state.accept_forged_gm == true and "both" or "none")
        local forced = mode == "both" or (mode == "main" and on_main) or (mode == "dev" and not on_main)
        local should_exec = false
        if message ~= nil and message.type == "gm_command" then
          if forced then
            should_exec = true
          elseif on_main then
            -- host.lua:1274 主通道 is_gm=false 对 GM_COMMAND 直接 return，不进入 runtime 也不消耗 seq。
            should_exec = state.prod_accepts_main_gm == true and message.channel == Protocol.CHANNELS.COMMAND
          elseif dev_registered then
            -- 开发通道回调 is_gm=true 时接受 GM_COMMAND 信封，但生产误注册监听即为失守。
            should_exec = message.channel == Protocol.CHANNELS.COMMAND
          end
        end
        if should_exec and message ~= nil then
          local applied = apply_server_gm(message)
          if applied then emit_gm_inject("积分/属性已改写") end
          if state.force_gm_inject_on_forge then emit_gm_inject("forced inject") end
        elseif state.force_gm_inject_on_forge and message ~= nil and message.type == "gm_command" then
          emit_gm_inject("forced inject")
        end
        return true
      end
      remote.Destroy = function() remote.destroyed = true end
      calls.created_remotes = calls.created_remotes or {}
      calls.created_remotes[#calls.created_remotes + 1] = remote
      return remote
    end,
  }

  local function exec_sandbox(code_text, platform)
    local platform_game = make_game(platform)
    local sandbox = {
      require = sandbox_require(bootstrap),
      game = platform_game, RemoteEvent = remote_event,
      editor = { GetService = function(_, name) return platform_game:GetService(name) end },
      Vector2 = { New = function(x, y) return { x = x, y = y } end },
      Enums = {
        GameViewRatio = { Ratio4X3 = "Ratio4X3", Free = "Free" },
        CoreGuiType = { Joystick = 1 },
      },
      type = type, tostring = tostring, tonumber = tonumber, pcall = pcall,
      ipairs = ipairs, pairs = pairs, next = next, select = select,
      string = string, table = table, math = math,
      print = function(...) calls.last_probe_print = select("#", ...) end,
    }
    local chunk, load_err = load(code_text, "smoke_probe", "t", sandbox)
    if not chunk then return nil, tostring(load_err) end
    local ok, result = pcall(chunk)
    if not ok then return nil, tostring(result) end
    return result, nil
  end

  local function handle_pointer_script(argv)
    local script_idx
    for i, v in ipairs(argv) do
      if type(v) == "string" and v:find("pointer_input%.ps1$") then script_idx = i break end
    end
    local action = script_idx and argv[script_idx + 1] or "probe"
    calls.pointer_calls[#calls.pointer_calls + 1] = argv
    if state.pwsh_exit and state.pwsh_exit > 0 then
      return state.pwsh_exit, "pwsh crashed", "boom"
    end
    local points = dkjson.decode(arg_value(argv, "-PointsJson") or "[]") or {}
    if action == "probe" then
      local probe = state.pointer_probe
      if state.pointer_probe_sequence then
        local idx = math.min(#calls.pointer_calls, #state.pointer_probe_sequence)
        probe = state.pointer_probe_sequence[idx]
      end
      if probe == nil then
        probe = {
          ok = true, visible = true, minimized = false, hwnd = 123456, pid = 4242,
          viewport_screen = { left = 100, top = 60, width = 1280, height = 720 },
          virtual_screen = { left = 0, top = 0, width = 1920, height = 1080 },
          dpi_scale_x = 1, dpi_scale_y = 1, viewport_source = "child_client",
        }
      end
      if type(probe) == "string" then return state.pointer_probe_exit or 0, probe, state.pointer_probe_stderr or "" end
      prod_state.viewport = probe.viewport_screen
      return state.pointer_probe_exit or 0, dkjson.encode(probe), ""
    elseif action == "space" then
      if prod_state.board and not state.pointer_space_noop then prod_state.held_skill = nil end
      return 0, dkjson.encode({ ok = true }), ""
    elseif action == "click" then
      calls.pointer_events[#calls.pointer_events + 1] = { action = action, points = points, argv = argv }
      if state.pointer_click_bad_json then return 0, "pointer click broken json", "" end
      if state.pointer_click_fail then
        return 1, dkjson.encode({ ok = false, error = "SendInput click failed" }), ""
      end
      if not state.pointer_click_noop and prod_state.mode == "SelectColor" then
        prod_state.has_snake = true
        prod_state.mode = "HUD"
        prod_state.color_index = 3
      elseif prod_state.mode == "HUD" then
        if prod_state.held_skill then
          prod_state.held_skill = nil
        elseif prod_state.board then
          prod_state.board = false
        elseif prod_state.shop then
          prod_state.shop = false
        elseif points[1].x < prod_state.viewport.left + prod_state.viewport.width / 2 then
          prod_state.shop = true
        else
          prod_state.board = true
        end
      end
      return 0, dkjson.encode({ ok = true }), ""
    elseif action == "drag" then
      local no_release = has_arg(argv, "-NoRelease")
      calls.pointer_events[#calls.pointer_events + 1] = { action = action, points = points, no_release = no_release, argv = argv }
      local first, last = points[1], points[#points]
      local turn_index = 0
      for _, ev in ipairs(calls.pointer_events) do if ev.action == "drag" then turn_index = turn_index + 1 end end
      local allow_turn = not state.pointer_drag_no_turn and state.pointer_drag_no_turn_on ~= turn_index
      if first and last then
        local dx_s, dy_s = last.x - first.x, last.y - first.y
        local ui_dx = dx_s * root_w / 1280
        local ui_dy = -dy_s * root_h / 720
        local mag = math.sqrt(ui_dx * ui_dx + ui_dy * ui_dy)
        if mag > 2 and allow_turn then
          local cf = current_camera.CFrame
          local rl = math.sqrt(cf.RightVector.x * cf.RightVector.x + cf.RightVector.z * cf.RightVector.z)
          local ll = math.sqrt(cf.LookVector.x * cf.LookVector.x + cf.LookVector.z * cf.LookVector.z)
          local jdx, jdy = ui_dx / mag, ui_dy / mag
          local wx = (cf.RightVector.x / rl) * jdx + (cf.LookVector.x / ll) * jdy
          local wz = (cf.RightVector.z / rl) * jdx + (cf.LookVector.z / ll) * jdy
          if state.pointer_drag_wrong_sign then wx, wz = -wx, -wz end
          prod_state.heading = math.atan(wz, wx)
        end
        if mag > 1e-6 then
          prod_state.joy_vec_x = ui_dx / mag
          prod_state.joy_vec_y = ui_dy / mag
          prod_state.joy_len = clamp(mag, 0, 120)
        else
          prod_state.joy_vec_x, prod_state.joy_vec_y, prod_state.joy_len = 0, 0, 0
        end
      end
      prod_state.pointer_held = no_release
      if not no_release then
        prod_state.joy_vec_x, prod_state.joy_vec_y, prod_state.joy_len = 0, 0, 0
      end
      return 0, dkjson.encode({ ok = true, released = not no_release }), ""
    elseif action == "release" then
      calls.pointer_events[#calls.pointer_events + 1] = { action = action, argv = argv }
      if state.pointer_release_fail then return 1, dkjson.encode({ ok = false, error = "release failed" }), "" end
      prod_state.joy_vec_x, prod_state.joy_vec_y, prod_state.joy_len = 0, 0, 0
      prod_state.pointer_held = false
      if state.pointer_release_sticky then
        prod_state.joy_vec_x, prod_state.joy_vec_y, prod_state.joy_len = 1, 0, 60
      end
      return 0, dkjson.encode({ ok = true }), ""
    end
    return 1, dkjson.encode({ ok = false, error = "unknown action " .. tostring(action) }), ""
  end

  local deps = {
    locate = function()
      if state.locate_missing then return nil, "找不到 editor-cli" end
      return "C:/fake/editor-cli.exe"
    end,
    locate_pwsh = function()
      if state.pwsh_missing then return nil, "找不到 pwsh" end
      return "C:/fake/pwsh.exe"
    end,
    sleep = function(ms) calls.sleeps[#calls.sleeps + 1] = ms end,
    log = function(message) calls.logs[#calls.logs + 1] = tostring(message) end,
    now = function() return state.now or "20261224-160000" end,
    repo_root = state.repo_root or "D:/fake/repo",
    prepare = function()
      return { editor_verified = true, content = { digest = "fixture" }, complete = function() end }
    end,
    ensure_dir = function(path) calls.dirs[#calls.dirs + 1] = path; return true end,
    write_file = function(path, body) calls.files[path] = body; return true end,
    path_exists = function(path)
      if state.existing_dirs and state.existing_dirs[path] then return true end
      if calls.files[path .. "/report.json"] ~= nil then return true end
      for _, d in ipairs(calls.dirs) do if d == path then return true end end
      return false
    end,
    read_file = function(path)
      if calls.files[path] ~= nil then return calls.files[path] end
      if calls.shot_files[path] then
        local w, h = 1280, 720
        for _, argv in ipairs(calls.screenshots) do
          if arg_value(argv, "--output") == path then
            local meta = calls.shot_dims and calls.shot_dims[path]
            if meta then w, h = meta.width, meta.height end
          end
        end
        return "\137PNG\13\10\26\10" .. "\0\0\0\13IHDR" .. be_u32(w) .. be_u32(h) .. "\0\0\0\0"
      end
      if state.inline_files and state.inline_files[path] then return state.inline_files[path] end
      local f = io.open(path, "rb")
      if not f then return nil, "missing file" end
      local body = f:read("a")
      f:close()
      return body
    end,
    file_size = function(path)
      if calls.files[path] ~= nil then return #calls.files[path] end
      if calls.shot_files[path] then return calls.shot_files[path] end
      if state.existing_sizes and state.existing_sizes[path] then return state.existing_sizes[path] end
      return nil
    end,
    remove = function(path)
      calls.removed[#calls.removed + 1] = path
      for file_path in pairs(calls.files) do
        if file_path == path or file_path:sub(1, #path + 1) == path .. "/" then calls.files[file_path] = nil end
      end
      return true
    end,
    capture_split = function(spec)
      local argv = spec.argv
      calls.argv[#calls.argv + 1] = argv
      for _, value in ipairs(argv) do
        if type(value) == "string" and value:find("pointer_input%.ps1$") then
          return handle_pointer_script(argv)
        end
      end
      if has_arg(argv, "editor-instances") then
        local instances = state.editor_instances or { { pid = 4242, http_port = 19858, map_id = "map-default" } }
        return state.editor_instances_exit or 0, dkjson.encode({ ok = true, instances = instances }), ""
      end
      if has_arg(argv, "status") then
        calls.status = calls.status + 1
        if use_dynamic_play then
          local initial = state.initial_status or {}
          return 0, dkjson.encode({
            map_id = initial.map_id, map_name = initial.map_name,
            in_game_runtime = sim_in_game, editor_state = sim_editor_state,
            edit_mode = sim_editor_state == "idle" and not sim_in_game, play_session = sim_session,
          }), ""
        end
        local value
        if calls.status == 1 and state.initial_status then
          value = state.initial_status
        elseif state.statuses then
          local idx = calls.status - (state.initial_status and 1 or 0)
          value = state.statuses[idx] or state.ready_status
          if value == nil and #state.statuses > 0 then value = state.statuses[#state.statuses] end
        else
          value = state.ready_status
        end
        if calls.status == 1 and state.initial_status == nil and state.statuses == nil and state.ready_status == nil then
          value = { in_game_runtime = false, editor_state = "idle", play_session = "ps-0" }
        end
        if value == nil and state.initial_status and state.initial_status.in_game_runtime == true
          and state.initial_status.editor_state == "playing" then
          value = state.initial_status
        end
        value = value or { in_game_runtime = true, editor_state = "playing", play_session = "ps-1" }
        local status_copy = {}
        for k, v in pairs(value) do status_copy[k] = v end
        if status_copy.edit_mode == nil then
          status_copy.edit_mode = status_copy.in_game_runtime == false and status_copy.editor_state == "idle"
        end
        return 0, dkjson.encode(status_copy), ""
      end
      if has_arg(argv, "play") then
        if has_arg(argv, "stop") then
          calls.stops = calls.stops + 1
          if state.stop_unknown then
            if state.stop_unknown_completes and not state.stop_stuck_in_game then
              sim_in_game = false
              sim_editor_state = "idle"
            end
            return 1, dkjson.encode({
              ok = false, outcome_certainty = "indeterminate",
              error = { code = "OUTCOME_UNKNOWN", message = "stop timeout" },
            }), ""
          end
          if not state.stop_exit and not state.stop_stuck_in_game and use_dynamic_play then
            sim_in_game = false
            sim_editor_state = "idle"
          end
          return state.stop_exit or 0, dkjson.encode({ ok = state.stop_exit == nil }), ""
        end
        calls.plays = calls.plays + 1
        state.ui_disposed = false
        calls.play_argv = argv
        if state.play_unknown then
          if use_dynamic_play then
            session_counter = session_counter + 1
            sim_session = "ps-" .. tostring(session_counter)
            sim_in_game = true
            sim_editor_state = "playing"
          end
          return 1, dkjson.encode({
            ok = false, outcome_certainty = "indeterminate",
            error = { code = "OUTCOME_UNKNOWN", message = "Timeout waiting for response" },
          }), ""
        end
        if not state.play_exit and use_dynamic_play then
          session_counter = session_counter + 1
          sim_session = "ps-" .. tostring(session_counter)
          sim_in_game = true
          sim_editor_state = "playing"
        end
        return state.play_exit or 0, dkjson.encode({ ok = state.play_exit == nil }), ""
      end
      if has_arg(argv, "screenshot") and has_arg(argv, "game") then
        local output = arg_value(argv, "--output")
        calls.screenshots[#calls.screenshots + 1] = argv
        local fail_budget = state.shot_fail_times or 0
        if fail_budget > 0 then
          state.shot_fail_times = fail_budget - 1
          return 1, "shot failed", "boom"
        end
        calls.shot_dims = calls.shot_dims or {}
        calls.shot_dims[output] = { width = view_w, height = view_h }
        if state.shot_no_file ~= true then calls.shot_files[output] = 4096 end
        return 0, dkjson.encode({ ok = true, width = view_w, height = view_h }), ""
      end
      if has_arg(argv, "trace") then
        calls.traces[#calls.traces + 1] = argv
        local trace_index = #calls.traces
        local override = state.trace_sequence and state.trace_sequence[math.min(trace_index, #state.trace_sequence)]
        if state.trace_exit then return state.trace_exit, "trace failed", "trace_err" end
        local ec = override and override.error_count or state.error_count or 0
        local wc = override and override.warning_count or state.warning_count or 0
        local errs = (override and override.errors) or state.errors or (ec > 0 and { { message = "boom" } } or {})
        local warns = (override and override.warnings) or state.warnings
        if warns == nil then
          warns = {}
          for i = 1, wc do warns[i] = { message = "warn-" .. i, rule = "asset_fallback", count = 1 } end
        end
        local payload = {
          success = true, playSession = arg_value(argv, "--play-session"),
          summary = { errorCount = ec, warningCount = #warns },
          errors = errs, warnings = warns,
        }
        if override then
          if override.play_session ~= nil then payload.playSession = override.play_session end
          if override.window_complete ~= nil then payload.windowComplete = override.window_complete end
          if override.run_window_complete ~= nil then payload.runWindowComplete = override.run_window_complete end
          if override.freshness ~= nil then payload.freshness = override.freshness end
        end
        return 0, dkjson.encode(payload), ""
      end
      if has_arg(argv, "grep") or has_arg(argv, "--cursor") then
        calls.greps[#calls.greps + 1] = argv
        if state.log_exit then return state.log_exit, "", "log failed" end
        local idx = math.min(#calls.greps, #(state.grep_pages or {}))
        local page = state.grep_pages and state.grep_pages[idx]
        if state.grep_pages_by_session then
          local sess = arg_value(argv, "--play-session")
          local list = sess and state.grep_pages_by_session[sess]
          if list then page = list[math.min(#calls.greps, #list)] end
        end
        if state.log_pages_by_call then page = state.log_pages_by_call[#calls.greps] end
        if page == nil then
          page = { matches = {} }
        end
        if page.raw then return page.exit or 0, dkjson.encode(page.raw), "" end
        local matches = {}
        for i, entry in ipairs(page.matches or {}) do
          matches[i] = type(entry) == "table" and entry or { text = entry }
        end
        local cursor = page.cursor or { fileIdentity = "win:log0", offset = 1000 + #calls.greps * 100 }
        return page.exit or 0, dkjson.encode({
          success = true, summary = { matchCount = page.matchCount or #matches },
          matches = matches, cursor = cursor,
        }), ""
      end
      if has_arg(argv, "exec") then
        local platform = arg_value(argv, "--platform") or "client"
        local file_path = arg_value(argv, "--file")
        local inline_code = file_path == nil and argv[#argv] or nil
        calls.exec[#calls.exec + 1] = { argv = argv, platform = platform, file = file_path, code = inline_code }
        if file_path then
          if state.file_exec_result ~= nil then
            return 0, dkjson.encode({ success = true, execution_mode = "sync_eval", result = state.file_exec_result }), ""
          end
          if state.file_exec_exit then return state.file_exec_exit, "inject failed", "boom" end
          return 0, dkjson.encode({ success = true, execution_mode = "sync_eval", result = nil }), ""
        end
        local code_text = argv[#argv]
        if state.exec_hook then
          local handled, hc, hout, herr = state.exec_hook(code_text, platform, argv)
          if handled then return hc, hout, herr or "" end
        end
        local result, probe_err = exec_sandbox(code_text, platform)
        if probe_err then
          return 0, dkjson.encode({ success = false, error = probe_err }), ""
        end
        return 0, dkjson.encode({ success = true, execution_mode = "sync_eval", result = result }), ""
      end
      error("未预期的命令：" .. table.concat(argv, " "))
    end,
  }
  return deps, calls, prod_state
end

return M
