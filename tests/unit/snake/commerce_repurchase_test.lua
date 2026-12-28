-- 复活商城复购、限购边界与付费复活按次购买契约：#156 验收行为经 Host 与 RevivePanel 公开门面回归。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Host = require("server.gate.api").Host
local UiKit = require("client.arena_panels.api")
local H = require("tests.support.arena_test_helpers")
local FakeHost = require("tests.support.fake_host")
local FakeUiFactory = require("tests.support.fake_ui_factory")
local HH = require("tests.support.host_test_helpers")
local GoodsCatalog = require("tests.support.server_gate_harness").GoodsCatalog

local Config = Kernel.Config
local UP, MD, MT, CH, RS = Protocol.UPGRADES, Protocol.REVIVE_MODES, Protocol.MESSAGE_TYPES,
  Protocol.CHANNELS, Protocol.REJECTION_REASONS
local raw_id, eq, same, ok_t = GoodsCatalog.get_raw_id, assert.are.equal, assert.are.same, assert.is_true

describe("复活商城复购与限购公开门面契约", function()
  local fake, store, com, seq

  local function cleanup()
    if fake == nil then return end
    Host.dispose()
    fake:uninstall()
    fake = nil
  end

  local function reset()
    cleanup()
    fake = FakeHost.new()
    fake:install()
    store, com, seq = fake:account_store(), fake.commodity_service, 0
    HH.mount_with_gm()
  end

  after_each(cleanup)

  local function spawn(acc, rec)
    store.data[acc] = rec
    local p = fake:make_player(acc)
    HH.spawn_board_player(fake, p)
    HH.wait_until_revive_waiting(fake, p)
    return p
  end

  local function send(p, msg) HH.send_command_as(fake, p, msg) end

  local function buy(p, rid, product)
    seq = seq + 1
    send(p, assert(Protocol.new_message(MT.PURCHASE_REQUEST, seq, { request_id = rid, product = product })))
  end

  local function revive(p, mode, rid)
    seq = seq + 1
    send(p, assert(Protocol.new_message(MT.CHOOSE_REVIVE, seq, { request_id = rid, mode = mode })))
  end

  local function shop_msgs() return HH.collect_channel(fake, CH.SHOP) end

  local function revive_msgs()
    return HH.collect_channel(fake, CH.REVIVE, function(m) return m.type == MT.REVIVE_RESULT end)
  end

  local function panel_for(p)
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory)
    panel:Init()
    panel:Update(assert(HH.latest_snapshot_any(fake, p)))
    for _, ch in ipairs({ CH.SHOP, CH.REVIVE }) do
      fake:remote(ch).OnClientEvent:Connect(function(payload)
        panel:apply_receipt(assert(Protocol.decode_payload(payload)))
      end)
    end
    return panel, factory.nodes
  end

  local function snap(p) return assert(HH.latest_snapshot_any(fake, p)) end

  it("永久变大从 1/30 连购至 2/30 且每笔只升一级，重复完成通知不重复发货", function()
    reset()
    local price = Config.PERMANENT_UPGRADES.SIZE.PRICE_GOLD_BEANS
    local p = spawn("acc-size", HH.make_account_record(price * 5, 0, { SIZE = 1 }))
    local panel, nodes = panel_for(p)
    eq("1/30", nodes.revive_shop_SIZE_level.Text)
    ok_t(panel:begin_purchase(UP.SIZE, "size-2"))
    buy(p, "size-2", UP.SIZE)
    same({ 1, raw_id(UP.SIZE), 10 }, {
      #com.prompt_calls, com.prompt_calls[1].raw_goods_id, com.prompt_calls[1].show_time,
    })
    same({ "待确认", false }, {
      nodes.revive_shop_SIZE_button_text.Text, nodes.revive_shop_SIZE_button.TouchEnabled,
    })
    com:complete_purchase(raw_id(UP.SIZE), 1, p)
    HH.advance_snapshots(fake, 1)
    same({ 2, "2/30", "购买", true, "购买成功" }, {
      store.data["acc-size"].permanent_levels.SIZE, nodes.revive_shop_SIZE_level.Text,
      nodes.revive_shop_SIZE_button_text.Text, nodes.revive_shop_SIZE_button.TouchEnabled,
      nodes.revive_feedback_text.Text,
    })
    local lp = snap(p).local_player
    same({ 2, 30, false, price * 5 }, {
      lp.upgrades.SIZE, lp.shop.SIZE.max_level, lp.shop.SIZE.at_max_level, lp.gold_beans,
    })
    com:complete_purchase(raw_id(UP.SIZE), 1, p)
    HH.advance_snapshots(fake, 1)
    same({ 2, 1 }, { store.data["acc-size"].permanent_levels.SIZE, #shop_msgs() })
    panel:Update(snap(p))
    ok_t(panel:begin_purchase(UP.SIZE, "size-3"))
    buy(p, "size-3", UP.SIZE)
    eq(2, #com.prompt_calls)
    com:complete_purchase(raw_id(UP.SIZE), 1, p)
    HH.advance_snapshots(fake, 1)
    same({ 3, "3/30" }, { store.data["acc-size"].permanent_levels.SIZE, nodes.revive_shop_SIZE_level.Text })
  end)

  it("五项永久强化最后一次可购，满级后按钮置灰且服务端拒绝超限", function()
    for _, prod in ipairs({ UP.SNAKE_BODY, UP.SIZE, UP.SPEED, UP.MAGNET, UP.REVIVE_TIME_CARD }) do
      reset()
      local spec = Config.PERMANENT_UPGRADES[prod]
      local lv = {}
      lv[prod] = spec.MAX_LEVELS - 1
      local acc = "acc-max-" .. prod
      local p = spawn(acc, HH.make_account_record(spec.PRICE_GOLD_BEANS * 3, 0, lv))
      local panel, nodes = panel_for(p)
      local prefix = "revive_shop_" .. prod .. "_"
      same({ spec.MAX_LEVELS - 1 .. "/" .. spec.MAX_LEVELS, "购买", true }, {
        nodes[prefix .. "level"].Text, nodes[prefix .. "button_text"].Text, nodes[prefix .. "button"].TouchEnabled,
      })
      ok_t(panel:begin_purchase(prod, prod .. "-last"))
      buy(p, prod .. "-last", prod)
      eq(1, #com.prompt_calls)
      com:complete_purchase(raw_id(prod), 1, p)
      HH.advance_snapshots(fake, 1)
      same({ spec.MAX_LEVELS, spec.MAX_LEVELS .. "/" .. spec.MAX_LEVELS, "已满级", false }, {
        store.data[acc].permanent_levels[prod], nodes[prefix .. "level"].Text,
        nodes[prefix .. "button_text"].Text, nodes[prefix .. "button"].TouchEnabled,
      })
      local lp = snap(p).local_player
      ok_t(lp.shop[prod].at_max_level == true and lp.upgrades[prod] == spec.MAX_LEVELS)
      panel:Update(snap(p))
      assert.is_false(panel:begin_purchase(prod, prod .. "-over"))
      buy(p, prod .. "-over", prod)
      local msgs = shop_msgs()
      eq(2, #msgs)
      H.assert_fields(msgs[2], { ok = false, reason = RS.MAX_LEVEL, product = prod })
      same({ 1, spec.MAX_LEVELS }, { #com.prompt_calls, store.data[acc].permanent_levels[prod] })
    end
  end)

  it("两种付费复活仅作用于当次等待，再次阵亡后可重新购买且重放不重复复活", function()
    for _, c in ipairs({
      { mode = MD.KEEP_REVIVE, field = "gold_beans", price = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS },
      { mode = MD.PARADISE_COIN, field = "paradise_coins", price = Config.REVIVE.PARADISE_COIN_REVIVE_PRICE },
    }) do
      reset()
      local bal = c.price * 3
      local acc = "acc-" .. c.mode
      local rec = HH.make_account_record(c.field == "gold_beans" and bal or 0, c.field == "paradise_coins" and bal or 0)
      local p = spawn(acc, rec)
      local panel, nodes = panel_for(p)
      local function buy_revive(n)
        local rid = c.mode .. "-" .. n
        panel:Update(snap(p))
        local m = panel:view().modes_by_id[c.mode]
        same({ true, true, "", false }, { m.available, m.enabled, m.status_text, m.pending })
        ok_t(panel:begin_revive(c.mode, rid))
        revive(p, c.mode, rid)
        eq(n, #com.prompt_calls)
        eq(raw_id(c.mode), com.prompt_calls[n].raw_goods_id)
        same({ "待确认", false }, {
          nodes["revive_mode_" .. c.mode .. "_status"].Text,
          nodes["revive_mode_" .. c.mode .. "_button"].TouchEnabled,
        })
        com:complete_purchase(raw_id(c.mode), 1, p)
        HH.advance_snapshots(fake, 1)
        local msgs = revive_msgs()
        H.assert_fields(msgs[#msgs], { ok = true, mode = c.mode, request_id = rid })
        same({ n, bal }, { snap(p).local_player.session_revive_count, store.data[acc][c.field] })
      end
      buy_revive(1)
      com:complete_purchase(raw_id(c.mode), 1, p)
      HH.advance_snapshots(fake, 1)
      same({ 1, 1 }, { snap(p).local_player.session_revive_count, #revive_msgs() })
      HH.wait_until_revive_waiting(fake, p)
      buy_revive(2)
      same({ 2, 2 }, {
        snap(p).local_player.session_revive_count, store.data[acc].lifetime_revive_count,
      })
    end
  end)
end)
