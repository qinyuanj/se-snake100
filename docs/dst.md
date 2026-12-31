# 交易确定性模拟、调度轨迹与固定回归（#197、#199、#201）

在仓库根用 Lua 5.4 和仓库已有的 `dkjson` 运行；写新反例或种子还需 `lfs`。不需要编辑器、JVM 或 `tools/cli.lua`。
这是 [ADR-0007](adr/0007-multi-dimensional-verification-and-device-fast-loop.md) 的交易切片；L2 固定回归与 L3 探索通过[统一计划](verification-plan.md)接入。

```sh
lua tools/dst.lua run docs/examples/dst_failure.json dst-trace.json
lua tools/dst.lua replay dst-trace.json
```

示例故意断言变大升两级。第 2 毫秒付款，写入让出 5 毫秒，第 7 毫秒选择先恢复再检查。
第一次写已落账但超时，重试不会重复升级。实际 `SIZE=1`，两条命令都应返回 **1**，
`failure_id` 都是 `expect:twice:SIZE`，实际选择为 `[1,1,1,2,1]`。这不是产品缺陷。
回放不读原场景，只需轨迹和相同版本的仓库、Lua 及依赖。

命令把本次实际轨迹作为 JSON 打到标准输出。`run` 还会覆盖指定的输出文件，父目录须存在；
请给不同场景使用不同路径。`replay` 只读，逐项核对版本、失败标识、运行期 nonce、实际选择、
每步观察与断言数，不依赖 JSON 键顺序。
退出码 **0** 表示至少一条断言通过且无失败，**1** 表示业务断言失败（回放时已确认一致），
**2** 表示输入、运行器、文件、零断言或回放一致性错误，不能算复现或通过。

## 场景格式

见[完整示例](examples/dst_failure.json)。`seed` 是无符号 32 位整数。
`initial.account_id` 用 1–64 个英数字或 `_.@-`，`initial.revives` 是初始累计复活次数，同时作为该账号“全服复活数”自定义存档的初始基线。
其余档案从零开始。每个场景一个账号；挂载后通过真实客户端入场、选色，再由离线 GM 夹具进入复活等待，
以此为虚拟时钟零点。重连只重新入场选色，不偷偷推进时钟或再次击杀玩家。

`events` 为 1–1024 个事件，每个有绝对整数毫秒 `at_ms` 和 `op`。时间（含恢复）不超过 120000 毫秒，
文件不超过 8 MiB。交易商品 `product` 支持 `SIZE`（变大）、`SPEED`（加速）、
`keep_revive`（保级复活）和 `paradise_coin`（乐园币复活）。

| `op` | 输入和作用 |
|---|---|
| `buy` | `product`；通过真实客户端生成购买或复活指令，可指定 `request_id`，否则用客户端生成的 ID。`drop: true` 丢弃上行包，或者 `delay_ms` 延后原玩家、原请求的投递。 |
| `pay` | `product`；向商品服务发送付款回调，`delay_ms` 延迟回调并保留发起时的玩家对象；重复事件即重复回调。 |
| `store` | 为该账号下一次 `UpdateAsync` 排队一次 `outcome`：`OK`、写前失败 `BEFORE` 或写后超时 `UNKNOWN`。可用 `pause_ms` 在写前让出。重试、本地档案落账等账号写入也消耗队列。 |
| `disconnect` / `reconnect` | 通过玩家移除和添加信号切换会话，同账号继续使用原档案。 |
| `retry_purchase` / `retry_board` | 通过 `Host` 补写该账号待决购买或待决榜单增量。 |
| `fail_projection` | 让复活榜对应的自定义存档“全服复活数”接下来的 `attempts` 次 `SetCustomArchive` 失败；失败后按 1 秒、2 秒、3 秒退避自动补写，超过自动重试上限后由离场或 `retry_board` 强制补写。 |
| `kill` / `mark_entity` | 前者走开发 GM 通道，在下一次虚拟心跳处理阵亡；后者保存当前公开快照的蛇体 ID，供后续比较。 |
| `observe` | 推进到指定时刻，只记录状态。 |
| `expect` | 唯一的 `id`、`field` 和 `value`；比较该步可观察值，首次不符即停止。 |

断言字段：`SIZE`、`SPEED`、`panels`、`writes`（尝试次数）、`receipts`（商店回执数）为数字，
`online`、最近回执的 `ok` 为布尔，`reason`、`receipt_id` 为字符串。没有回执时不虚构默认值。
每步还记录来源事件下标、实际操作、时刻以及适用的 `request_id`、`dropped`、`rejected`、
`yield_ms`、`clock_yield_ms`、`received`（新增回执）与 `updates`（每次实际写入结果和持久化等级）。
写入失败时以底层版本是否变化区分 `BEFORE` 和 `UNKNOWN`，而非复述注入标签。
新域的 `expect` 还可读取：

- 档案：`write_history`（逐次 `结果:变大等级`）、`orders`（已落档的请求顺序）、`retry`（补写返回值）。
- 榜单：`lifetime`（本地档案累计复活次数）、`deltas`（去重后的本地已处理源增量条数）、`ranked`（自定义存档已有一次成功归档）、`score`（自定义存档当前累计绝对值）、`projection_writes`（`SetCustomArchive` 尝试次数，含失败）、`board_retry`、`board_version`（自定义存档成功归档次数）、`delta_published`（本地已处理首个源增量且其累计值与自定义存档一致）。
- 复活：`waiting`、`same_entity`（与标记的蛇体对比）、`session_revives`、`review`（对应账号复核的原订单、模式和原因）、
  `revive_receipts`、`revive_result`（最近复活回执的订单、模式、结果及可选原因）。

这些新字段按断言选取，不改变历史轨迹已有字段。在需要快照的断言前显式推进时钟；`mark_entity` 不推进时间。

## 调度与隔离

- 时间只向最早待处理事件推进。时间变化先通过 `Input:advance` 和 `RunService.Heartbeat` 推进两端，
  同刻不补心跳。生产 `Purchase:advance` 继续按秒累积，同拍超时和补发改按账号、请求标识稳定排序。
- 同刻按入队顺序组成候选。`choices` 可省略或给出前缀；第 *n* 项是第 *n* 步的一基候选序号，
  单候选也记 `1`。每步消耗一次调度随机数，显式选择覆盖当步抽样。成功跑完后多余选择或任一步越界均报错。
  `delay_ms` 和 `pause_ms` 省略即同步，写 `0` 则同刻让出再排队。`deliver`、`callback`、
  `resume`、`resume_clock` 都会成为新的候选，并保留原事件下标。
- 调度流与交易随机流分离。生产默认仍用 `math.random`，宿主接线分别为 `Host.mount(random_int)`
  和 `Input.new(options, random_int)`，不覆盖请求前缀或内部状态。模拟器持有场景私有的随机流、
  模块缓存、引擎全局和 FakeHost，不改进程的 `package.loaded`、`math.randomseed` 或真实宿主。
  `loadfile` 仅在私有环境中加载仓库可信模块；轨迹只经 JSON 解码，不能指定模块、脚本或回调。

## 从有界探索到快速回归

日常只跑 L2 固定种子，不启动随机探索、缩减或外部服务：

```sh
lua tools/dst.lua fixed
lua tools/dst.lua fixed revive-shop
lua tools/dst.lua fixed persistence
lua tools/dst.lua fixed paid-revive
```

第一条跑[清单](../specs/dst/manifest.json)全部条目，其余按域筛选；扩域断言及异常对照见 [#201 的覆盖表](transaction-spec-coverage.md)。
`fixed [域 [清单.json]]` 按标识排序，
返回 `executed`、`assertions`、`failure_id` 和每条的 `results`（标识、域、种子、步数、断言数、失败标识）。
返回 **0** 才通过；首个业务失败立即返回 **1** 并附 `trace`。域未命中、输入缺失、版本不符、缺少调度选择、
无断言或通过时实际断言数与清单不符均返回 **2**。不要只看进程有输出就放行。

下面演示故意失败的场景；在仓库根使用未占用的文件名。前三条预期退出 **1**，最后一条预期 **0**，
表示已固化而非问题已修复。不要把这个错误期望加入正常回归。

```sh
lua tools/dst.lua explore docs/examples/dst_failure.json 5 found.json
lua tools/dst.lua shrink found.json short.json
lua tools/dst.lua replay short.json
lua tools/dst.lua pin short.json seed.json
```

### 有界调度采样

`explore <场景.json> <样本预算> [新反例.json]` 只采样给定事件与故障下的调度和运行期随机流。
保留场景显式 `choices` 前缀，想探索同刻顺序时应省略相应选择。首个样本沿用场景种子，后续从独立的
32 位种子流抽取；不因某次失败而换种子重试。预算为 1–10000 的整数，按样本计，不是毫秒或唯一路径数。
这是有界采样，重复调度也计入实际量，不证明穷举。

- 标准输出 JSON 的 `seed`、`budget` 为起始种子与请求预算，`seeds` 依次列出已尝试的种子；`executed`
  只计返回轨迹的样本（含业务失败）。`steps`、`assertions` 包含中断样本已完成的步骤和断言。
- 全部样本通过才返回 **0**；首个业务失败返回 **1**，附 `failure_id` 和完整 `trace`，可另存为新文件。
  零预算、任一样本空断言、运行中断或保存失败返回 **2**，报告附 `error`。文件无法读取或解码时直接报错退出 **2**。
  例如示例预算 5，实际只跑种子 197 的 1 个样本、5 步、1 条断言。

### 缩减与固化

1. 在能复现的版本上执行 `shrink`。先严格回放原件，尝试只保留目标断言，再分块删事件，直至逐项尝试；
   另试去掉 `delay_ms`、`pause_ms` 引入的让出。按来源事件、操作和出现顺序匹配同刻候选，重算一基序号，
   没有历史匹配时用原种子抽样。只接收不增加实际步数、种子和初始状态不变、失败标识和失败字段实测值都一致的结果。
   不改目标断言。非法候选不算复现。反复执行到没有可接受的单项删除，**不保证跨所有输入重写与调度排列的全局最短**。
2. 最终轨迹再次严格回放；不能再删时仍返回已核验的轨迹。原件漂移或非失败输入返回 **2**。
   `shrink`、`pin` 和 `explore` 的反例输出只用新路径，不覆盖原始证据。不同进程须使用各自的输出文件。
3. 用另一个进程 `replay` 核验后，修复前用 `pin` 从失败轨迹提取 `version`、`initial`、`seed`、`events`、`choices`。
   它只核验可复现性，不担保最小性。检查缩减后业务前置条件仍成立，再将种子放到 `specs/dst/`，
   在清单增加稳定标识及 `domain`、仓库相对 `path`、预期正整数 `assertions`。修复前后分别跑 `fixed`，
   应从指定失败变为通过；不要修改期望或用历史失败充当成功。修复若改变了调度形状，须复核并更新选择，不能随机补步放行。

### 计划与扩域接口

```lua
local Dst = require("tests.support.dst")
local Fixed = require("tests.support.dst_fixed")
local report = Dst.explore(Dst.read("docs/examples/dst_failure.json"), 5)
assert(not report.error and report.failure_id == "expect:twice:SIZE")
local seed = Fixed.pin(Dst.shrink(report.trace))
assert(Dst.run(seed).failure_id == report.failure_id)
local entries = Fixed.plan("revive-shop")
local result = Fixed.check("revive-shop")
assert(not result.failure_id and result.executed == #entries)
```

`Fixed.plan([domain[, manifest]])` 返回有序条目；`Fixed.run(entry[, on_step])` 在独立宿主上重跑输入，
而不是比较历史失败观察。提交前和 CI 用 `fixed` 执行完整清单，回执输入需包含清单、命中种子、命令及模拟器和业务实现的
传递依赖（含 `dst_host.lua` 私有加载的模块）；依赖不确定不可复用。本命令不自建缓存；仅本地提交前档位可复用规格回执。
可按同样格式注册更多域；新增事件或观察需同步更新 `dst_spec.lua`、`dst_host.lua` 与对应测试。

`Dst.run(spec[, on_step])` 返回新轨迹，不改输入；可通过 `on_step(step, assertions)` 在外层协程逐步交错场景。
内存探索允许纯观察，调用者须检查 `assertions`。`failure_id` 为 `false` 或 `expect:<id>:<field>`，
不依赖步号。缩减时保持断言及种子不变，删除事件后需同步调整选择；用 `run` 重算，不能拿旧观察冒充新轨迹。
非法候选或非法输入参数仍按契约直接拒绝，不生成轨迹；合法输入在场景驱动内抛出运行期异常时，保留异常发生前的调度选择、注入事件、观察结果、错误文本与稳定 `failure_id`（`error:<事件或操作>:<字段>`），并可由 `tools/dst.lua` 落盘后 `replay` 复核。`replay` 用于完整证据核验，不能用作忽略漂移的执行器。
不声称覆盖真实支付、存储配额、引擎性能及跨平台浮点差异。

## 验证记录

1. 基线 `c2cd4f4` 冷跑 886 项通过。先以客户端前缀、真实榜单增量键复现不可控随机，再接入随机端口。
2. 交换同拍订单使未排序回执出现 `b,a`，用稳定排序消除哈希顺序差异，不改超时和退避时长。
3. 从重复付款单写开始，依次验证同刻反转、写入前后故障、协程排队、乱序丢包、旧会话回调和超时。
   单独复现心跳内写入未让出，修正为独立心跳协程。交错同名账号并逆序独跑，对比完整轨迹。
4. 在子进程删除原场景后回放；篡改失败标识、观察、版本与选择，验证拒绝；用写哨兵文件的 Lua 文本确认不执行源码。
5. #199 在 `98fef87` 跑原 DST 13 项作为基线。先验证缺少缩减命令，再验证同刻反序从 5 步减到 3 步，
   保持 `expect:once:SIZE`。多面板用例暴露同标识下实测值从 2 变 0 的误缩，补上实测值约束。
6. 先复现零预算误绿，再用种子 199、2418886522 验证第二次失败即停和中断计量。
   对同账号种子逐步交错并与逆序执行比较完整轨迹，核对随机标识、时钟、等级和回执。
7. 定向变异仅在隔离副本执行，每次只改 `server/gate/purchase.lua` 一处。原版 `fixed` 两项通过；
   绕过 `processed_requests` 去重使 `expect:once:SIZE` 得到 2 而非 1，缩减固化后在原版恢复为 1；
   单独将超时通知也记作最终回执使 `expect:late-paid:receipts` 得到 1 而非 2。两次命令均返回 1。

```sh
busted tests/unit/snake/client_input_test.lua tests/unit/snake/purchase_state_machine_test.lua tests/integration/host_persistence_queue_test.lua
busted tests/integration/dst_test.lua tests/integration/dst_regression_test.lua tests/native/slow/dst_replay_test.lua
```
