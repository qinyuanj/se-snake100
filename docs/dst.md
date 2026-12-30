# 交易确定性模拟与调度轨迹（#197）

在仓库根用 Lua 5.4 和仓库已有的 `dkjson` 运行。不需要编辑器、JVM 或 `tools/cli.lua`。
这是 [ADR-0007](adr/0007-multi-dimensional-verification-and-device-fast-loop.md) 的交易切片；不替换现行门禁。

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
`initial.account_id` 用 1–64 个英数字或 `_.@-`，`initial.revives` 是初始累计复活次数。
其余档案从零开始。每个场景一个账号；挂载后通过真实客户端入场、选色，再由离线 GM 夹具进入复活等待，
以此为虚拟时钟零点。重连只重新入场选色，不偷偷推进时钟或再次击杀玩家。

`events` 为 1–1024 个事件，每个有绝对整数毫秒 `at_ms` 和 `op`。时间（含恢复）不超过 120000 毫秒，
文件不超过 8 MiB。交易商品 `product` 支持 `SIZE`（变大）和 `SPEED`（加速）。

| `op` | 输入和作用 |
|---|---|
| `buy` | `product`；客户端生成请求，`drop: true` 丢弃上行包，或者 `delay_ms` 延后原玩家、原请求的投递。 |
| `pay` | `product`；向商品服务发送付款回调，`delay_ms` 延迟回调并保留发起时的玩家对象；重复事件即重复回调。 |
| `store` | 为该账号下一次 `UpdateAsync` 排队一次 `outcome`：`OK`、写前失败 `BEFORE` 或写后超时 `UNKNOWN`。可用 `pause_ms` 在写前让出。重试、榜单投影等账号写入也消耗队列。 |
| `disconnect` / `reconnect` | 通过玩家移除和添加信号切换会话，同账号继续使用原档案。 |
| `observe` | 推进到指定时刻，只记录状态。 |
| `expect` | 唯一的 `id`、`field` 和 `value`；比较该步可观察值，首次不符即停止。 |

断言字段：`SIZE`、`SPEED`、`panels`、`writes`（尝试次数）、`receipts`（商店回执数）为数字，
`online`、最近回执的 `ok` 为布尔，`reason`、`receipt_id` 为字符串。没有回执时不虚构默认值。
每步还记录来源事件下标、实际操作、时刻以及适用的 `request_id`、`dropped`、`rejected`、
`yield_ms`、`clock_yield_ms`、`received`（新增回执）与 `updates`（每次实际写入结果和持久化等级）。
写入失败时以底层版本是否变化区分 `BEFORE` 和 `UNKNOWN`，而非复述注入标签。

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

## 给 #199 的接口

```lua
local Dst = require("tests.support.dst")
local original = Dst.read("dst-trace.json")
local replayed = Dst.replay(original)
local candidate = Dst.run({
  initial = original.initial, events = original.events, seed = original.seed, choices = original.choices,
})
assert(candidate.assertions > 0 and candidate.failure_id == replayed.failure_id)
Dst.write("candidate.json", candidate)
```

`Dst.run(spec[, on_step])` 返回新轨迹，不改输入；可通过 `on_step(step)` 在外层协程逐步交错场景。
内存探索允许纯观察，调用者须检查 `assertions`。`failure_id` 为 `false` 或 `expect:<id>:<field>`，
不依赖步号。缩减时保持断言及种子不变，删除事件后需同步调整选择；用 `run` 重算，不能拿旧观察冒充新轨迹。
非法候选或运行器异常会抛错，不是业务反例。`replay` 用于完整证据核验，不能用作忽略漂移的执行器。
缩减、预算探索和固定回归种子归 #199；不声称穷举或覆盖真实支付、存储配额、引擎性能及跨平台浮点差异。

## 验证记录

1. 基线 `c2cd4f4` 冷跑 886 项通过。先以客户端前缀、真实榜单增量键复现不可控随机，再接入随机端口。
2. 交换同拍订单使未排序回执出现 `b,a`，用稳定排序消除哈希顺序差异，不改超时和退避时长。
3. 从重复付款单写开始，依次验证同刻反转、写入前后故障、协程排队、乱序丢包、旧会话回调和超时。
   单独复现心跳内写入未让出，修正为独立心跳协程。交错同名账号并逆序独跑，对比完整轨迹。
4. 在子进程删除原场景后回放；篡改失败标识、观察、版本与选择，验证拒绝；用写哨兵文件的 Lua 文本确认不执行源码。

```sh
busted tests/unit/snake/client_input_test.lua tests/unit/snake/purchase_state_machine_test.lua tests/integration/host_persistence_queue_test.lua
busted tests/integration/dst_test.lua tests/native/slow/dst_replay_test.lua
```
