# 百人贪吃蛇大战 SE 草稿商品对齐与满级边界验收（#156）

2026-12-29 验收通过。使用 `editor-cli 0.23.4`（SDK `10.0.404`）指定 `--editor-instance 百人贪吃蛇大战`（`http_port=19857`），`map current` 命中 SE 草稿 `map_key=ayXsPlBQdpLodBAG`（`map_id=6b25ec3e50507692e8741006`）。实机编辑态商品修改与初轮 `code diff`（97 个地图脚本零差异）在 `e34a338` 基线启动并已 `map save` 落盘；后续 `smoke --release-check` 与全量离线门禁及归档提交基于父提交 `8a80d33` 验证通过。

## 7 件正式商品与道具配置回读

编辑态按 `server/gate/goods_catalog.lua` 的 `list()` 调用 `GetGoods` / `GetCommodity`，试玩服务端（会话 `e61ebc6`）双路比对 `GetGoods()[rawId]` 与 `GetGoodsInfo(rawId)`。全部 7 件商品均保持原有编辑态商品名不变，`IsForSale == true`、`ConsumptionMode == 1`（按数量消耗）、`BatchLimit == 1`、`Status == 1`（`Pending`）、`ReviewState == 1`，报价与 `common/arena_rules/config.lua` 完全一致。

| 编辑态商品名 | 商城键 | RawId | CommodityId | 报价（编辑态 / 试玩服） | IsForSale | ConsumptionMode | BatchLimit | PurchaseLimit / Type | 精简后简介（编辑态 / 试玩服一致） |
| --- | --- | --- | ---: | --- | --- | ---: | ---: | --- | --- |
| 永久蛇身 | `SNAKE_BODY` | `ayx0SFBQdmOAyYV8` | 1744464569 | 5 金豆 / GOLD 5 | true | 1 | 1 | 999 / 1 | 出生蛇身+1节，账号永久生效。 |
| 永久移速 | `SPEED` | `ayx0SVBQdmOAyYV9` | 1651411100 | 15 金豆 / GOLD 15 | true | 1 | 1 | 999 / 1 | 出生速度+10%，账号永久生效。 |
| 永久体型 | `SIZE` | `ayx0SlBQdmOAyYV+` | 1562138688 | 10 金豆 / GOLD 10 | true | 1 | 1 | 999 / 1 | 出生体型+10%，账号永久生效。 |
| 永久磁力 | `MAGNET` | `ayx0S1BQdmOAyYV/` | 2019622318 | 20 金豆 / GOLD 20 | true | 1 | 1 | 999 / 1 | 吸收半径+0.5m，账号永久生效。 |
| 复活时间卡 | `REVIVE_TIME_CARD` | `ayx0TFBQdmOAyYWA` | 1561642201 | 5 金豆 / GOLD 5 | true | 1 | 1 | 999 / 1 | 复活等待-5秒，账号永久生效。 |
| 保级复活 | `keep_revive` | `ayx0WlBQdmOAyYWG` | 2131191051 | 5 金豆 / GOLD 5 | true | 1 | 1 | 999 / 1 | 本次复活保留积分和蛇身。 |
| 乐园币复活 | `paradise_coin` | `ayx0W1BQdmOAyYWH` | 1072042032 | 100 乐园币 / GALLERY 100 | true | 1 | 1 | 999 / 1 | 本次复活重置积分和蛇身。 |

### `PurchaseLimit = 0` 实测结论与回落原因

本轮按计划先将 7 件商品与对应道具的 `PurchaseLimit` 统一写入 `0`（两端编辑态与试玩服均回读为 `0`），并分别测试了两种 `PurchaseLimitType`：

1. `PurchaseLimit = 0`、`PurchaseLimitType = 1`（会话 `be93305`）：试玩服务端回读 `PurchaseLimit == 0`，但官方购买面板将按钮渲染为置灰不可点的 **「已购买」**。
2. `PurchaseLimit = 0`、`PurchaseLimitType = 0`（会话 `5fee8a9`）：试玩服务端回读 `PurchaseLimit == 0`、`PurchaseLimitType == 0`，但官方购买面板仍将按钮渲染为置灰 **「已购买」**（证据见 [plim0-already-purchased.png](plim0-already-purchased.png)）。

结论：SE 编辑器与运行时在 `ConsumptionMode == 1` 下实际将 `PurchaseLimit = 0` 按「限购 0 次（已达上限）」而非「不限购」处理。因此将全部 7 件商品与对应道具恢复并保持平台可用上限 `PurchaseLimit = 999`、`PurchaseLimitType = 1`（会话 `e61ebc6` 验证全部恢复为正常黄色价格购买按钮），同时 5 项 **PermanentUpgrade** 等级上限由地图服务端与 `DataStore` 作为唯一权威严格把关。

## 双视口官方购买面板无截断验收

分别在 `1185×889`（`Ratio4X3`，会话 `e61ebc6`，EUI `1920×1441`）与 `1031×425`（`Free`，会话 `3b7e344`，EUI `2620×1080`）两个独立试玩会话中逐项打开全部 7 件商品的官方购买面板并截取完整视口图。逐张核对确认每项商品名称、简介、价格按钮与「消耗」标识均完整可读、无右侧截断；两轮会话停止后 `log trace` 均为 `FRESH_COMPLETE`（各 0 错误、0 告警）。

| 商品 | 1185×889 完整视口（会话 `e61ebc6`） | 1031×425 完整视口（会话 `3b7e344`） | 判读结论 |
| --- | --- | --- | --- |
| 永久蛇身（5 金豆） | [1185x889-snake-body.png](1185x889-snake-body.png) | [1031x425-snake-body.png](1031x425-snake-body.png) | 「消耗」+ 5 金豆 + 简介完整无截断 |
| 永久移速（15 金豆） | [1185x889-speed.png](1185x889-speed.png) | [1031x425-speed.png](1031x425-speed.png) | 「消耗」+ 15 金豆 + 简介完整无截断 |
| 永久体型（10 金豆） | [1185x889-size.png](1185x889-size.png) | [1031x425-size.png](1031x425-size.png) | 「消耗」+ 10 金豆 + 简介完整无截断 |
| 永久磁力（20 金豆） | [1185x889-magnet.png](1185x889-magnet.png) | [1031x425-magnet.png](1031x425-magnet.png) | 「消耗」+ 20 金豆 + 简介完整无截断 |
| 复活时间卡（5 金豆） | [1185x889-revive-time-card.png](1185x889-revive-time-card.png) | [1031x425-revive-time-card.png](1031x425-revive-time-card.png) | 「消耗」+ 5 金豆 + 简介完整无截断 |
| 保级复活（5 金豆） | [1185x889-keep-revive.png](1185x889-keep-revive.png) | [1031x425-keep-revive.png](1031x425-keep-revive.png) | 「消耗」+ 5 金豆 + 简介完整无截断 |
| 乐园币复活（100 乐园币） | [1185x889-paradise-coin.png](1185x889-paradise-coin.png) | [1031x425-paradise-coin.png](1031x425-paradise-coin.png) | 「消耗」+ 100 乐园币 + 简介完整无截断 |

## SE 实机边界验收与测试账号存档还原

在会话 `e61ebc6` 中对测试账号 `_b64_YVY0aFJQRThnK1RCT09UWA` 逐项验证 5 项 **PermanentUpgrade** 的最后一级可购态与满级拒购态，并通过公开运维入口 `Host.load_account` 同步服务端账号存档。

- **测前原始等级（`rev=201`）：** `SNAKE_BODY=1, SIZE=1, SPEED=1, MAGNET=0, REVIVE_TIME_CARD=1`。
- **最后一级可购态（`98/99`、`29/30`、`29/30`、`29/30`、`11/12`）：** 为保证充足的复活等待截屏窗口，实测分两阶段执行：阶段 1 将前 4 项设为最后一级（`98/99`、`29/30`、`29/30`、`29/30`）并将减时卡保持 `0/12`，确认 **ReviveShop** 中 4 项按钮均显示「购买」且 `TouchEnabled == true`（蓝色 `RGB 62,138,235`），逐项触发对应按钮 `OnClicked` 均成功弹出对应官方购买面板；阶段 2 将减时卡升至 `11/12`（入窗快照日志 `[156:PENULT5_UI]` 确认 5 项同时处于 `98/99, 29/30, 29/30, 29/30, 11/12` 且全部显示「购买」可点击），点击减时卡按钮后立即弹出「复活时间卡」官方面板（因 `11/12` 减时卡使当前会话复活倒计时缩短至 1 秒，延迟 1.2 秒截屏时已自动复活回到局内 HUD，右上角官方面板仍完整可见）。全部 5 项均未执行真钱付款，超时后恢复：
  - 永久蛇身 `98/99`：[boundary-penult-snake-body.png](boundary-penult-snake-body.png)
  - 永久变大 `29/30`：[boundary-penult-size.png](boundary-penult-size.png)
  - 永久加速 `29/30`：[boundary-penult-speed.png](boundary-penult-speed.png)
  - 永久吸力 `29/30`：[boundary-penult-magnet.png](boundary-penult-magnet.png)
  - 减时卡 `11/12`：[boundary-penult-revive-time-card.png](boundary-penult-revive-time-card.png)
- **满级拒购态（`99/99`、`30/30`、`30/30`、`30/30`、`12/12`）：**
  - 同屏界面截屏见 [boundary-max5-shop.png](boundary-max5-shop.png)，全部 5 项按钮均置灰不可点（文案「已满级」、`TouchEnabled == false`、禁用色 `RGB 216,211,200`）。
  - 在 `ReviveWaiting` 下经公开协议 `Bootstrap.input():purchase_request` 直接向服务端发送全部 5 项购买请求，服务端均立即返回 `purchase_result`（`ok=false, reason=max_level`）且未弹出任何官方购买面板：`REVIVE_TIME_CARD (12/12)`、`SNAKE_BODY (99/99)`、`SIZE (30/30)`、`SPEED (30/30)`、`MAGNET (30/30)`。
- **测后存档还原与双重回读：** 经 `DataStore:UpdateAsync` 与 `Host.load_account` 恢复为测前原始等级，服务端独立 `DataStore:GetAsync` 回读（`rev=367`）为 `SNAKE_BODY=1, SIZE=1, SPEED=1, MAGNET=0, REVIVE_TIME_CARD=1`，客户端商城等级快照同步回读为 `1/99, 1/30, 1/30, 0/30, 1/12`，完全还原。

## `smoke` 防回归校验与全量门禁

- **代码变更：** `tools/smoke.lua` 服务端商品只读探针新增 `info.BatchLimit ~= 1` 校验并在报告中记录每项 `batch_limit`；`tests/native/release_check_test.lua` 与 `tests/native/playtest_fake.lua` 补齐离线单测（覆盖 `BatchLimit == 1` 通过与 `BatchLimit` 为 `0 / nil / 2` 失败）。
- **生产实机冒烟：**
  ```powershell
  lua tools/cli.lua smoke --editor-instance 百人贪吃蛇大战 --expect-mode prod --release-check --screenshot
  ```
  会话 `0457791` 全部 8/8 项通过（报告见本地 `evidence/playtest-20261229-140445/report.json`），7 件商品均回读 `batch_limit=1`、`ok=true`，生产边界 0 个 `gm_` 节点、`send_gm` 拒绝、伪造积分差为 0；停玩后 `log trace` 为 `FRESH_COMPLETE`（0 错误、0 告警），编辑器恢复 `edit_mode=true`、`in_game_runtime=false`、`editor_state=idle`。
- **离线验证门禁：**
  - `lua tools/cli.lua test fast --compact`：809 successes / 0 failures / 0 errors / 0 pending
  - `lua tools/cli.lua emmylua`：门禁通过，0 条存量诊断
  - `lua tools/cli.lua test full --no-cache --compact`：834 successes / 0 failures / 0 errors / 0 pending
  - `busted --run=full`：834 successes / 0 failures / 0 errors / 0 pending（与 CLI 全量总数一致）

本地原始回读与日志证据位于 `evidence/commerce-156-20261229/`（`server-goods-readback.json`、`session-e61ebc6-trace.json`、`session-3b7e344-trace.json`、`session-0457791-smoke-trace.json`）及 `evidence/playtest-20261229-140445/`。
