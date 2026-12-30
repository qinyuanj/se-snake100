local Protocol = require("common.arena_messages.api").Protocol
local UiKit = require("client.arena_panels.api")
local Spoke = require("common.packages.spoke.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")
local H = require("tests.support.arena_test_helpers")

local MAX_ROWS, BOARDS = 10, Protocol.LEADERBOARD_BOARDS
local TEXT_KINDS = { EUITextLabel = true, EUIButton = true }

local function lb_msg(seq, board, ver, entries)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, seq, {
    board = board, data_version = ver, entries = entries,
  })
end

local function apply_ok(p, seq, board, ver, entries)
  assert.is_true(p:apply_message(lb_msg(seq, board, ver, entries)))
end

local function new_lb()
  local f = FakeUiFactory.new()
  local p, n = UiKit.LeaderboardPanel.new(f):Init(), f.nodes
  return f, p, function(k) return n["leaderboard_" .. k] end
end

local function count_tree(nd)
  local s = 1
  for _, ch in ipairs(nd.children) do s = s + count_tree(ch) end
  return s
end

local function overlaps(a, b)
  return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
end

local function assert_in(a, b, label)
  assert.is_true(a.w > 0 and a.h > 0 and a.x >= b.x - 1 and a.y >= b.y - 1
    and a.x + a.w <= b.x + b.w + 1 and a.y + a.h <= b.y + b.h + 1, label)
end

local function assert_vis_geom(f, sw, sh)
  local vp = { x = 0, y = 0, w = sw, h = sh }
  for _, nd in ipairs(f.order) do
    if nd:is_effectively_visible() and nd ~= f.nodes.leaderboard_content and nd.parent ~= f.nodes.leaderboard_content then
      local r = nd:world_rect()
      assert_in(r, vp, nd.name)
      if TEXT_KINDS[nd.kind] then assert.is_true(nd.FontSize >= 12 and r.h >= nd.FontSize, nd.name) end
    end
  end
end

local function gsnap(f)
  local out = {}
  for i, nd in ipairs(f.order) do
    local r = nd:world_rect()
    out[i] = { nd.name, r.x, r.y, r.w, r.h, nd.FontSize, nd:is_effectively_visible() }
  end
  return out
end

local function assert_row(g, row, rk, pl, val)
  local p = "row_" .. row
  assert.is_true(g(p .. "_rank").Text == rk and g(p .. "_player").Text == pl and g(p .. "_value").Text == val, p)
end

describe("client.arena_panels LeaderboardPanel 榜单面板", function()
  it("战斗榜滚动 200 行且固定个人行，深行同版刷新与切榜不建点", function()
    local factory, panel, get = new_lb()
    local count = factory.create_count
    panel:Relayout(1920, 1080)
    local entries = {}
    for index = 1, 200 do entries[index] = { rank = index, account_id = "p" .. index, value = index } end
    local message = lb_msg(1, "kills", 1, entries)
    message.self_entry = { ranked = true, rank = 208, value = 5 }
    panel:apply_message(message)
    panel:set_battle(true)
    local list, mine = get("list"), get("self")
    assert.are.equal("EUIListView", list.kind)
    assert.is_true(list.ClippingEnabled and list.ScrollEnabled and list.TouchEnabled)
    assert.are.equal(list.parent, mine.parent)
    assert.is_true(get("content"):world_rect().h >= 200 * 24)
    assert.are.equal("我的名次 208", get("self_rank").Text)
    assert.are.equal("5", get("self_value").Text)
    assert.are.equal("200", get("row_200_value").Text)
    entries[200].value = 8888
    message.self_entry = { ranked = false, value = 6 }
    panel:apply_message(message)
    assert.are.equal("8888", get("row_200_value").Text)
    assert.are.equal("我的名次 未上榜", get("self_rank").Text)
    assert.are.equal("6", get("self_value").Text)
    message.self_entry = { ranked = false, value = 9, rank_unavailable = true }
    panel:apply_message(message)
    assert.are.equal("名次暂不可用", get("self_rank").Text)
    assert.are.equal("9", get("self_value").Text)
    assert.is_true(get("tab_revives"):simulate_click())
    assert.are.equal("我的名次 —", get("self_rank").Text)
    assert.are.equal("—", get("self_value").Text)
    assert.is_false(get("row_200_value").Visible)
    assert.is_true(get("tab_kills"):simulate_click())
    assert.are.equal("8888", get("row_200_value").Text)
    panel:set_battle(false)
    assert.is_true(get("modal_mask").Visible)
    assert.are.equal("p1", get("podium_1_player").Text)
    assert.are.equal("4", get("row_1_rank").Text)
    assert.are.equal(count, factory.create_count)
  end)

  it("个人行按版投影、同版刷新不猜顺位，旧消息不沿用上次个人数据", function()
    local _, panel = new_lb()
    local message = lb_msg(1, BOARDS.KILLS, 2, {})
    local board = panel:view().boards_by_id.kills
    message.self_entry = { ranked = true, rank = 201, value = 0, display_name = "甲" }
    assert.is_true(panel:apply_message(message))
    message.self_entry.rank = 2
    assert.are.equal(201, board.self_entry.rank)
    assert.has_error(function() board.self_entry.value = 42 end)
    message.self_entry = { ranked = true, value = 7 }
    assert.is_true(panel:apply_message(message))
    assert.is_nil(board.self_entry.rank)
    assert.are.equal(7, board.self_entry.value)
    message.self_entry = { ranked = false, rank = 1, value = 3 }
    assert.is_false(panel:apply_message(message))
    assert.are.equal(7, board.self_entry.value)
    message.self_entry = { ranked = false, rank = 1, value = 3, rank_unavailable = true }
    assert.is_false(panel:apply_message(message))
    assert.is_false(board.self_entry.unavailable)
    message.self_entry = { ranked = false, value = 9, rank_unavailable = true }
    assert.is_true(panel:apply_message(message))
    assert.is_true(board.self_entry.unavailable and board.self_entry.rank == nil)
    assert.are.equal(9, board.self_entry.value)
    apply_ok(panel, 2, BOARDS.KILLS, 2, {})
    assert.is_nil(board.self_entry)
  end)

  it("Init 建齐两榜与平台区且幂等，Update/apply_message 原样投影、过滤 NPC 并支持 R4 昵称", function()
    local f, p, g = new_lb()
    local init_cnt, bg = f.create_count, g("modal_bg")
    assert.is_true(g("modal_mask") ~= nil and bg ~= nil and g("modal_mask").parent == nil
      and bg.parent == nil and #f.order == 1 + count_tree(bg))
    for _, nd in ipairs(f.order) do assert.is_false(nd.Visible, nd.name) end
    assert.are.equal(g("list"), g("content").parent)
    for row = 1, Protocol.LIMITS.MAX_LEADERBOARD_ENTRIES do
      for _, col in ipairs({ "_rank", "_player", "_value" }) do
        assert.are.equal(g("content"), g("row_" .. row .. col).parent)
      end
    end
    for _, pid in ipairs({ { "contribution", "贡献榜" }, { "coins", "投币榜" } }) do
      assert.are.equal(pid[2], g("platform_" .. pid[1] .. "_text").Text)
    end
    p:Init()
    assert.is_true(f.create_count == init_cnt and #f.order == init_cnt)
    assert.has_error(function() UiKit.LeaderboardPanel.new(nil) end)

    p:Update(nil)
    p:set_battle(true)
    assert.is_true(g("empty").Visible and g("empty").Text == "暂无上榜数据")
    assert.is_true(g("tab_kills_text").Text == "人屠榜" and g("tab_revives_text").Text == "复活榜")
    assert.is_false(g("platform_contribution"):simulate_click())
    local plat, pb = p:view().platform_boards, Protocol.PLATFORM_LEADERBOARD_BOARDS
    assert.are.equal(2, #plat)
    for i, sp in ipairs({ { pb.CONTRIBUTION.id, "贡献榜" }, { pb.COINS.id, "投币榜" } }) do
      H.assert_fields(plat[i], { id = sp[1], source = "platform_default", self_hosted = false, title = sp[2] })
    end

    p:Update(lb_msg(20, BOARDS.KILLS, 3, {
      { rank = 2, account_id = "acc-2", value = 9 }, { rank = 5, account_id = "acc-1", value = 4 },
    }))
    local kv = p:view().boards_by_id.kills
    assert.is_true(kv.has_data and kv.data_version == 3 and #kv.entries == 2
      and not g("empty").Visible and g("row_1_rank").Visible and not g("row_3_rank").Visible)
    H.assert_fields(kv.entries[1], { rank = 2, account_id = "acc-2", value = 9 })
    H.assert_fields(kv.entries[2], { rank = 5, account_id = "acc-1", value = 4 })
    assert_row(g, 1, "2", "acc-2", "9")
    assert_row(g, 2, "5", "acc-1", "4")

    apply_ok(p, 21, BOARDS.REVIVES, 2, { { rank = 1, account_id = "acc-9", value = 12 } })
    assert.is_true(g("tab_revives"):simulate_click())
    assert.are.equal(2, #p:view().boards_by_id.kills.entries)
    assert_row(g, 1, "1", "acc-9", "12")

    assert.is_true(g("tab_kills"):simulate_click())
    apply_ok(p, 22, BOARDS.KILLS, 4, {
      { rank = 1, account_id = "acc-real", value = 8 },
      { rank = 2, account_id = "npc-1", value = 99, kind = Protocol.ENTITY_KINDS.NPC },
      { rank = 3, account_id = "acc-real-2", value = 2 },
    })
    local rv = p:view().boards_by_id.kills
    assert.is_true(#rv.entries == 2 and rv.entries[1].rank == 1 and rv.entries[1].account_id == "acc-real"
      and rv.entries[2].rank == 3 and rv.entries[2].account_id == "acc-real-2" and not g("row_3_rank").Visible)
    assert_row(g, 1, "1", "acc-real", "8")
    assert_row(g, 2, "3", "acc-real-2", "2")
    assert.is_false(p:apply_message(lb_msg(23, BOARDS.KILLS, 3, { { rank = 1, account_id = "stale", value = 1 } })))
    assert.is_false(p:apply_message(lb_msg(24, "contribution", 1, {})))
    assert.is_true(g("row_1_player").Text == "acc-real" and f.create_count == init_cnt)

    local _, p2, g2 = new_lb()
    p2:set_battle(true)
    local first = lb_msg(1, BOARDS.KILLS, 1, {
      { rank = 1, account_id = "_b64_abc", value = 12, display_name = "一只小飘飘," },
      { rank = 2, account_id = "_b64_def", value = 5 },
    })
    assert.is_true(p2:apply_message(first))
    assert.is_not_nil(p2:Update(assert(Protocol.decode(assert(Protocol.encode(first))))))
    local e1 = p2:view().boards_by_id.kills.entries[1]
    assert.is_true(g2("row_1_player").Text == "一只小飘飘," and g2("row_2_player").Text == "_b64_def"
      and e1.display_text == "一只小飘飘," and e1.account_id == "_b64_abc")
    apply_ok(p2, 2, BOARDS.KILLS, 2, { { rank = 1, account_id = "_b64_abc", value = 13 } })
    assert.is_true(g2("row_1_player").Text == "_b64_abc"
      and not g2("row_2_rank").Visible and g2("row_2_player").Text == "")
    p2:set_visible(false)
    apply_ok(p2, 3, "kills", 2, { { rank = 1, account_id = "_b64_abc", value = 14 } })
    assert.is_false(g2("row_1_rank").Visible)
    p2:set_visible(true)
    assert.are.equal("14", g2("row_1_value").Text)
    for _, v in ipairs({ "", string.rep("a", 65), 123, false }) do
      local ok, err = p2:apply_message({
        type = Protocol.MESSAGE_TYPES.LEADERBOARD, channel = Protocol.CHANNELS.LEADERBOARD,
        board = BOARDS.KILLS, data_version = 3,
        entries = { { rank = 1, account_id = "acc-x", value = 1, display_name = v } },
      })
      assert.is_true(ok == false and err ~= nil)
    end
    assert.are.equal("_b64_abc", g2("row_1_player").Text)
  end)

  it("外部 Manual 树在冲刷前零写，同版回放立即拷贝且等值不穿透", function()
    local f, p, g = new_lb()
    local tree = Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(b) p:attach_spoke(b) end))
    local row = g("podium_1_value")
    local writes, msg = row.set_text_calls, lb_msg(1, "kills", 1, { { rank = 1, account_id = "acc-1", value = 5 } })
    p:Relayout(1920, 1080)
    assert.is_true(p:apply_message(msg))
    msg.entries[1].value = 8
    assert.are.equal(writes, row.set_text_calls)
    tree:flush()
    assert.is_true(row.Text == "5" and row.Visible)
    assert.is_true(p:apply_message(msg))
    assert.are.equal("5", row.Text)
    tree:flush()
    assert.are.equal("8", row.Text)
    writes = row.set_text_calls
    assert.is_true(p:apply_message(msg))
    tree:flush()
    assert.is_true(row.set_text_calls == writes and tree.fault == nil)
    p:dispose()
    tree:dispose()
    f:dispose()
  end)

  it("Relayout 在横屏与竖屏下原地重排宽栏、领奖台与独立平台入口", function()
    assert.has_error(function() UiKit.LeaderboardPanel.new(FakeUiFactory.new()):Relayout(1920, 1080) end)
    local f, p, g = new_lb()
    p:Update(nil)
    for idx, b in ipairs({ { BOARDS.KILLS, "kills" }, { BOARDS.REVIVES, "revives" } }) do
      local entries = {}
      for i = 1, MAX_ROWS do entries[i] = { rank = i, account_id = b[2] .. "-" .. i, value = 100 - i } end
      apply_ok(p, 29 + idx, b[1], 1, entries)
    end
    local init_cnt, fonts = f.create_count, {}

    local function wr(k) return g(k):world_rect() end

    for _, res in ipairs({
      { 1920, 1080, false }, { 1280, 720, false }, { 2560, 1440, false },
      { 720, 1280, true }, { 1024, 600, false }, { 844, 390, false },
    }) do
      local sw, sh = res[1], res[2]
      assert.is_true(p:Relayout(sw, sh))
      assert_vis_geom(f, sw, sh)
      local bg_r, st = wr("modal_bg"), assert(g("modal_bg").StretchArea)
      local safe = {
        x = bg_r.x + st.left, y = bg_r.y + st.top, w = bg_r.w - st.left - st.right, h = bg_r.h - st.top - st.bottom,
      }
      assert.is_true(g("title"):is_effectively_visible())
      assert.is_true(g("tab_kills"):simulate_click())
      for _, k in ipairs({ "list", "self", "title", "close", "podium_1", "podium_2", "podium_3" }) do
        assert_in(wr(k), safe, k)
      end
      assert.is_true(wr("list").w >= safe.w * 0.95)
      assert.is_true(wr("podium_1").y < wr("podium_2").y and wr("podium_2").x < wr("podium_1").x)
      assert.is_false(overlaps(wr("list"), wr("self")))
      for _, bid in ipairs({ "kills", "revives" }) do
        assert.is_true(g("tab_" .. bid):simulate_click())
        local cr, vis_rows, prev_r = wr("content"), MAX_ROWS - 3, nil
        assert.are.equal(bid .. "-1", g("podium_1_player").Text)
        for row = 1, MAX_ROWS do
          local rp, show = "row_" .. row, row <= vis_rows
          for _, col in ipairs({ "_rank", "_player", "_value" }) do
            assert.are.equal(show, g(rp .. col):is_effectively_visible(), rp .. col)
            if show then assert_in(wr(rp .. col), cr, rp .. col) end
          end
          if show then
            local r1, r2, r3 = wr(rp .. "_rank"), wr(rp .. "_player"), wr(rp .. "_value")
            assert.is_true(r1.y == r2.y and r2.y == r3.y and r1.x + r1.w <= r2.x + 1 and r2.x + r2.w <= r3.x + 1)
            local rr_row = { x = r1.x, y = r1.y, w = r3.x + r3.w - r1.x, h = r1.h }
            if prev_r ~= nil then
              assert.is_true(prev_r.y + prev_r.h <= rr_row.y + 1 and not overlaps(prev_r, rr_row))
            end
            prev_r = rr_row
          end
        end
      end
      for _, pid in ipairs({ "contribution", "coins" }) do
        assert.is_true(g("platform_" .. pid):simulate_click())
        assert_vis_geom(f, sw, sh)
        assert.is_true(g("empty"):is_effectively_visible() and not g("self").Visible and not g("list").Visible)
        assert.are.equal(pid, p:view().selected_board)
        H.assert_fields(g("platform_" .. pid).Color, { r = 255, g = 224, b = 130, a = 255 })
      end
      assert.is_false(overlaps(wr("platform_contribution"), wr("platform_coins")))
      assert.are.equal(init_cnt, f.create_count)
      fonts[sw] = g("title").FontSize
    end
    assert.is_true(fonts[1280] < fonts[1920] and fonts[1920] < fonts[2560])

    assert.is_true(g("tab_kills"):simulate_click())
    assert.is_true(p:Relayout(1920, 1080))
    assert.are.equal("10", g("row_7_rank").Text)
    local snap, lw, lh = gsnap(f), f.layout_width, f.layout_height
    for _, bad in ipairs({
      { 0, 1080 }, { 1920, 0 }, { -1, 1080 }, { 0 / 0, 1080 },
      { 1920, 0 / 0 }, { math.huge, 1080 }, { nil, 1080 }, { 1920, nil },
    }) do assert.is_false(p:Relayout(bad[1], bad[2])) end
    assert.are.same(snap, gsnap(f))
    assert.is_true(f.layout_width == lw and f.layout_height == lh and f.create_count == init_cnt)
  end)
end)
