# 百人贪吃蛇大战 SE 草稿商品验收（#94）

2026-12-29 验收通过。在 `main@ac00388` 用 `editor-cli 0.23.4` 核验。指定 `--editor-instance 百人贪吃蛇大战` 后，`map current` 和 `map list` 按 `map_key=ayXsPlBQdpLodBAG` 命中同一份 SE 草稿（`draft`）。当前账号同名结果为草稿 1、已发布 0。仓库、宿主与地图的 97 个脚本一致。

## 商品与道具

试玩会话 `911e858` 中，7 件商品均返回 `IsForSale=true`，可见且在商城展示。商品和对应道具各有 7 件待审核、0 件正常上架。SE 的 `GoodsStatus` 和 `CommodityReviewState` 均将 `1` 定义为 `Pending`（待审核），仅 `3`（`Normal`）计入正常上架。

| 编辑态商品名 | RawId | 编辑态道具报价 | 试玩服 Price | 玩法报价 | IsForSale | Status | ReviewState |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 永久蛇身 | `ayx0SFBQdmOAyYV8` | 5 金豆 | GOLD 5 | 5 金豆 | true | 1 | 1 |
| 永久移速 | `ayx0SVBQdmOAyYV9` | 15 金豆 | GOLD 15 | 15 金豆 | true | 1 | 1 |
| 永久体型 | `ayx0SlBQdmOAyYV+` | 10 金豆 | GOLD 10 | 10 金豆 | true | 1 | 1 |
| 永久磁力 | `ayx0S1BQdmOAyYV/` | 20 金豆 | GOLD 20 | 20 金豆 | true | 1 | 1 |
| 复活时间卡 | `ayx0TFBQdmOAyYWA` | 5 金豆 | GOLD 5 | 5 金豆 | true | 1 | 1 |
| 保级复活 | `ayx0WlBQdmOAyYWG` | 5 金豆 | GOLD 5 | 5 金豆 | true | 1 | 1 |
| 乐园币复活 | `ayx0W1BQdmOAyYWH` | 100 乐园币 | GALLERY 100 | 100 乐园币 | true | 1 | 1 |

商品 ID 取自 `server/gate/goods_catalog.lua` 的 `list()`。编辑态按 RawId 调用 `GetGoods`，按返回的 `CommodityId` 调用 `GetCommodity`。试玩服对比 `GetGoods()[rawId]` 和 `GetGoodsInfo(rawId)`。两路的 `RawId`、`ProductId` 均等于目录 ID，`Status` 均与编辑态一致。按 `Enums.CurrencyType` 解析 `Price` 后逐项对照 `common/arena_rules/config.lua`。编辑态道具货币 ID 为金豆 `10000594`、乐园币 `10000169`，对应服务端键为 `GOLD=1`、`GALLERY=0`。

7 件商品各含 1 件对应道具，均为 `ConsumptionMode=1`（`Amount`，按数量消耗），`PurchaseLimit=999`、`PurchaseLimitType=1`、`BatchLimit=0`、`IsTimeLimit=false`。

查询失败、核验字段缺失、两端结果不一致的商品各 0 件。

## 官方购买面板

通过复活商城可交互按钮的 `OnClicked` 打开官方面板。下表两次均等待面板自动关闭，随后按钮仍显示「待确认」。收到 `purchase_timeout` 后按钮恢复，两轮均在倒计时结束时免费复活。下表使用客户端接收的快照拍号，每秒 30 拍，快照间隔约 0.1 秒。

| 官方面板 | 会话复活次数 | 开窗请求拍 | 超时恢复拍 | 免费复活拍 |
| --- | ---: | ---: | ---: | ---: |
| [保级复活 · 5 金豆](keep-panel.png) | 9 | 6651 | 7104 | 7238 |
| [乐园币复活 · 100 乐园币](coin-panel.png) | 10 | 7359 | 7809 | 8046 |

商城「永久变大」对应官方面板「永久体型」，报价 10 金豆。在 1185×889 画面中，官方面板的说明末尾被右边缘截断，商品名与报价完整可见。会话复活次数为 20 时，第 18333 拍和第 18870 拍先后打开该面板，第 18783 拍和第 19320 拍分别收到超时回执。两次均相隔 450 拍（15 秒），体型等级始终为 1/30。[首次开窗](check-panel.png) · [同轮重开](check2-panel.png)

## 主动关窗后同轮重试

会话复活次数为 22 时，保级复活的两次购买请求均发生在同一轮 47 秒的复活等待内。时刻为 2026-12-29 编辑器本地时间（UTC+8）。开窗取商城按钮回调时刻，关窗取 CLI 点击关闭键的时间区间，并用点击后的截图确认面板消失。

| 时刻 | 快照拍 | 结果 |
| --- | ---: | --- |
| 12:24:28.288 | 21315 | [打开保级复活面板](timed-panel.png)，剩余 45.6 秒，按钮变成「待确认」 |
| 12:24:30.261–30.376 | — | 在 1185×889 游戏画面点击关闭键 `(1139, 114)`，[面板消失，按钮仍禁用](timed-after.png) |
| 12:24:41.209 | 21702 | 开窗后约 12.9 秒，宽限期内 `TouchEnabled=false` |
| 12:24:43.342–43.348 | 21768 | 收到 `purchase_timeout`，[按钮恢复](timed-restored.png)，`TouchEnabled=true`，剩余 30.5 秒 |
| 12:24:47.365 | 21888 | [再次打开同一官方面板](timed2-panel.png)，剩余 26.5 秒 |
| 12:25:02.411–02.433 | 22338 | 第二次收到 `purchase_timeout`，按钮恢复，剩余 11.5 秒 |
| 12:25:13.878 | 22683 | 倒计时结束，免费复活，计数升至 23 |

两次从开窗请求到按钮恢复分别为 15.060 秒、15.068 秒，符合玩法规格 5.3 和 #88 的 10 秒展示加 5 秒宽限。两次开窗后保级复活按钮的 `TouchEnabled` 均变为 `false`，收到各自的回执后均恢复为 `true`。以截图左上角为原点，在按钮底色处 `(690, 684)` 取样，关窗后、恢复后、再次开窗后的画面 RGB 依次为灰色 `(209, 208, 200)`、黄色 `(247, 197, 80)`、灰色 `(209, 208, 200)`。

全会话共 8 次未付款请求，均返回 `ok=false`、`purchase_timeout`。五项永久强化等级按蛇身、体型、移速、磁力、复活时间卡顺序均保持 `1/1/1/0/1`，付费复活 0 次。

## 生产冒烟与原始记录

```powershell
lua tools/cli.lua smoke --editor-instance 百人贪吃蛇大战 --expect-mode prod --release-check --screenshot
```

会话 `46187c8` 通过 8/8 项。双端 `GM_ENABLED=false`，客户端 `gm_` 节点 0 个，开发通道 `snake_gm_dev` 未注册，伪造指令积分差为 0。两次试玩停止后，按会话执行 `log trace` 均为 `FRESH_COMPLETE`，各 0 错误、0 告警。最终状态为 `edit_mode=true`、`in_game_runtime=false`、`editor_state=idle`。

本地原始证据归档在 `evidence/commerce-94-20261229/`，包括地图身份 `map-current.json` 与 `map-list.json`、逐项比对 `catalog.json`、审核枚举 `goods-status.json` 与 `review-state.json`、关窗操作 `timed-cross.json`、面板截图、时序 `timeline.log`、会话日志 `catalog-trace.json` 与 `smoke-trace.json`。生产冒烟报告和截图位于 `evidence/playtest-20261229-122606/`。
