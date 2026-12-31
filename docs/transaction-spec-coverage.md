# 交易与付费复活覆盖对照（#201 → #203）

本文只对照业务行为和退出条件；操作顺序与精确期望以 [AgNesse 页](../specs/agnesse/ReviveShop/)和
[DST 固定种子](../specs/dst/manifest.json)为准。下表按 **L2** 记录。旧行号相对 `a11c48d`。
夹具通过真实 `Input` 与 `Host`、网络指令和快照、平台商品回调以及存储端口读写；复核使用
`Host.get_account_errors()`。没有新增生产导出或改动产品语义。

## 持久化与复活榜

| 新规格与固定种子 | 可观察业务断言 | 旧用例和删除边界 |
| --- | --- | --- |
| [ACCOUNT-RETRY](../specs/agnesse/ReviveShop/AccountRetry.md)；`account-before` / `account-unknown` | 写前失败未落档，写后超时已记原单但未回执；重复付款不能代替补写，重连后补写只确认原单、不重升级，再补时已无待决。 | [`host_purchase_timeout_test.lua:224`](../tests/integration/host_purchase_timeout_test.lua#L224) 仅补写和幂等断言重叠；保留两种付费复活余额、载入同步、减时卡和对局事件。不是整条删除候选。 |
| [CALLBACK-RACE](../specs/agnesse/ReviveShop/CallbackRace.md)；`callback-first` / `disconnect-first` | 10ms 同刻只交换原玩家付款与移除顺序；在线先付款才有回执，重连不会补发离线回执给新玩家；重放只落一档、升一级。 | [`purchase_interleaving_test.lua:219`](../tests/integration/purchase_interleaving_test.lua#L219) 及 [`host_purchase_receipt_test.lua:371`](../tests/integration/host_purchase_receipt_test.lua#L371) 仅原玩家归属、迟到幂等重叠；保留预检、发件箱清理、发送失败及零余额。 |
| [LEADERBOARD-RETRY](../specs/agnesse/ReviveShop/LeaderboardRetry.md)；`leaderboard-retry` | 付款重放与档案写后超时仍只加一个复活增量；自定义存档四次绝对值写入失败期间本地档案保持原值且不记已处理增量；离场或离线强制补写成功后才归档并落一次原增量 ID；重连再补不增加自定义存档写入、本地累计、已处理增量或成功归档版本。 | [`host_persistence_queue_test.lua`](../tests/integration/host_persistence_queue_test.lua) 的自定义存档失败退避、多账号互不阻塞、历史基线累计和归档成功后才落账用例覆盖当前机制。旧 `OrderedDataStore` 单账号补写→投影断言已随迁移删除；仍检查失败时零归档，保留广播载荷、跨账号键排序、首错停下、错误重试次数和读写让出。 |

## 付费复活

| 新规格与固定种子 | 可观察业务断言 | 旧用例和删除边界 |
| --- | --- | --- |
| [PAID-REVIVE](../specs/agnesse/ReviveShop/PaidRevive.md)；`paid-revive-exclusive` | 同一次等待只开一个面板，另一个模式回执冲突；重复付款不增加回执或复活次数，下一次阵亡可选另一模式。 | [`purchase_interleaving_test.lua:488`](../tests/integration/purchase_interleaving_test.lua#L488) 保留三种升级同时开窗期间第二模式付费复活仍被拒绝的冲突断言；保留其他商品并行、超时与商品路由。 [`commerce_repurchase_test.lua:162`](../tests/integration/commerce_repurchase_test.lua#L162) 保留面板状态、实际商品 ID、两种模式各自复购与余额。 |
| [STALE-REVIVE](../specs/agnesse/ReviveShop/StaleRevive.md)；`paid-revive-old-generation` / `paid-revive-old-session` | 两种模式的旧订单在免费复活后的下一次等待均只记一条原订单复核和一条拒绝回执；蛇体、等待、会话与累计次数保持不变。重连后，旧指令不开窗、旧回调不认领新订单；只允许新订单自己的回调成功。 | **已整条删除**：`a11c48d:tests/integration/purchase_interleaving_test.lua:855`，「付费复活离开当次复活等待后的迟到付款仍入复核账本且不触发二次复活」。两种模式、订单/模式/原因、唯一复核和拒绝回执、同蛇体与两种复活计数均逐项接替。 |
| `PURCHASE-PAID-QUEUE`（#196 已迁）及以上两页 | 前序写挂起时，已付款的后序订单不会再超时；指定冲突分支只有两次开窗，两项各加一级。 | [`purchase_interleaving_test.lua:547`](../tests/integration/purchase_interleaving_test.lua#L546) 补齐存储端口的 `A,B` 订单顺序后移除 `conflict = true` 分支；保留 `conflict = false` 面板抛错、减时等级下的下一轮等待边界，以及尚未单独证明等价的混合断言。 |

## 定向变异

`python tools/agnesse/run.py mutate --out tmp/agnesse-201` 先跑全域原版 `run` 和 `fixed`，再逐个复制工作树并
只改一个锚点。变异须在指定行显示业务失败，且实测值精确匹配；无断言、无法定位、忽略、异常、断言行变少或
仅仅非零退出均不算捕获。DST 还须以退出码 `1` 返回指定失败标识和实测值。

| 被破坏的守卫 | AgNesse 精确失败标识与实测差异 | DST 精确失败标识 |
| --- | --- | --- |
| 已付款订单不再参与超时判定 | `PURCHASE-PAID-QUEUE-C-CONFLICT`：`C:false:conflict` → `B:false:purchase_timeout` | 本项是 #196 规格变异 |
| 已落账请求复用原回执 | `ACCOUNT-RETRY-ONCE`：等级 `1` → `2` | `account-unknown` / `expect:account-once:SIZE` |
| 榜单本地累计入账公式 | `LEADERBOARD-SOURCE-ONCE`：本地累计 `7` → `8` | `leaderboard-retry` / `expect:source-once:lifetime` |
| 两种付费复活共享互斥槽 | `PAID-REVIVE-SINGLE-PANEL`：面板 `1` → `2` | `paid-revive-exclusive` / `expect:one-panel:panels` |
| 付款只能作用于原蛇体 | `STALE-REVIVE-KEEP-REJECTED`：旧保级订单从 `false:invalid_state` 变成成功 | `paid-revive-old-generation` / `expect:generation-rejected:revive_result`；`paid-revive-old-session` / `expect:session-rejected:revive_result` |

## 退出条件与实施记录

1. #201 起始于 `3c4b33a`；先跑旧档案、榜单与购买交错基线，27 项通过。没有删除或改弱旧业务用例。
2. 档案页先因夹具缺失而失败，固定回归先因未知字段而失败；接入真实重连与补写后通过。榜单切片先确认固定种子拒绝未知操作，再接入榜单端口。双序断言先因种子未注册而失败，然后用真实回调固定两个次序。
3. 付费复活页先因缺观察和 GM 阵亡未提交而失败；改为在指定虚拟心跳执行阵亡，再以公开快照和复核账本验证。固定回归对同名账号逐步交错、逆序独跑，逐项比较完整轨迹；AgNesse 另验证全部页面在同进程复用及两个 Slim 进程并行。
4. 先写报告拒绝路径，再去掉首例专用判定，使用 [守卫目录](../tools/agnesse/scenarios.py) 和独立 Python 负例，排除错页、错值、失效行及假绿退出码。原始 JSON 与日志随 `--out` 保持在本地，不提交隔离副本。
5. #203 以 #202 的六车道本地证据、切换前双跑和定向变异为依据，只收敛表中一整条和三个片段。购买、复活和榜单原文件剩余 23 项均通过；不动原玩家归属、档案补写及复购混合用例。可信核验器逐页、逐种子核对断言下限，不能用其他页补数。双跑和外部阻断见[切换报告](verification-cutover.md)。

## #203 同一破坏的对账

旧版本四个过滤用例各先通过 1 项，再在独立副本破坏守卫。排队旧回执数 1→2、互斥旧开窗数 4→5、迟到复核记录 1→0，分别对应上表冲突、共享槽和旧蛇体变异；新增落档顺序从宿主档案读取，不用回执顺序推算。6 页下限升至 89，固定回归仍为 10 条 / 70 断言。

原 `OrderedDataStore` 榜单用例**未**拦截仅绕过 `ex` 的 `UNKNOWN` 变异，因它没有写后超时，不能以此声称同错。另独立把 `if ex ~= nil or entry.source_committed then` 改为 `if false then`，再单独把 `set_leaderboard_value` 的 `total` 实参改为 `total + 1`。旧源值和补写后投影分别从 1 变 2，新页 `lifetime` 和 `score` 分别从 7 变 8；`leaderboard-retry` 分别以 `expect:source-once:lifetime`、`expect:published:score` 退出 1，实测 8。两项只作 #203 旧榜实现切换证明，不扩大常规专项，也不代表当前 Archive + Embed Rank 实现。

迁移到自定义存档与平台内嵌榜后，原 `if ex ~= nil or entry.source_committed then` 锚点已不存在。当前定向变异改为把本地累计入账公式 `local nv = assert(math.tointeger(math.min(MAX_SCORE, rec[field] + delta)))` 中的 `delta` 改成 `delta + 1`；`LEADERBOARD-SOURCE-ONCE` 与 `leaderboard-retry` 的 `expect:source-once:lifetime` 均以本地累计 `7` → `8` 捕获。旧榜写入次数、源增量或成功归档版本的断言不能套用到新机制。

## #201 历史基线

本机实测：`run` 6 页 / 88 断言，`fixed` 10 条 / 70 断言，定向 DST 测试 22 项、Python 负例与守卫测试
7 项通过。用 `unittest` 加真实 `run` / `mutate` 采集覆盖后，`suite.py`、`mutation.py` 的最高 CRAP 为 `5.0`；
`dryer --threshold 0.8` 默认粒度无重复候选，`mutator` 对这两个文件抽查 16 个守卫位点，全部被拦截。

离线观察不能证明 SE 实际付款、平台限额、进程崩溃后的恢复、所有可达调度或跨平台运行时差异。上述交易对账不提供实机回执。
