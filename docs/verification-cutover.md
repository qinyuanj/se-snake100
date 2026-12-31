# #203 验证切换验收报告

本报告记录 [#194](https://github.com/qinyuanj/se-snake100/issues/194) 的 #203 切片：在证明覆盖等价后，收敛旧用例、旧门禁与旧缓存，并按实测更新运行说明。代码收敛提交为 `ab8cfe8`，基线为 `integrate/spec-194` 的 `a11c48d`；本报告只描述工作树证据，**不代表已合并、已上线、远端门禁通过或获得实机授权**。

## 1. 结论与范围

- 切换前在 `a11c48d` 全量双运行器通过：`lua tools/cli.lua test full --no-cache --compact` 与 `busted --run=full` 均为 928 成功、0 失败、0 错误、0 待决。切换后在 `ab8cfe8` 双边均为 914 成功、0 失败、0 错误、0 待决。双轴评审集中修复后（`task/194-review-fix`，见第 8 节）双边最新均为 920 成功、0 失败、0 错误、0 待决。
- 914 比 928 少 14 项，逐项为：整条删除的购买迟到付款集成用例 1 项、已删的 Lua 结果缓存测试 7 项、旧矩阵路由契约 1 项、`ci_scope_test.lua` 移除旧路由与脚本契约后净减 5 项。AgNesse 6 页 / 89 断言与 DST 固定回归 10 条 / 70 断言单列，不计入 Lua 数量。
- 本地六条离线车道在 `ab8cfe8` 全部退出 0；定向变异 10/10 命中指定业务失败；编辑、提交前与全量双跑均有固定环境冷/热实测。
- 保留专用静态与工具检查、原生与集成分片、统一验证计划、六车道和唯一 `gate`。没有删除生产导出，没有修改购买、复活或榜单产品语义。

收敛提交及理由：

| 提交 | 动作 | 验证理由 |
|---|---|---|
| `1bfac4f` | 购买排队页增加 `saved_orders` 落档顺序断言，清单下限 12→13 | 先因夹具缺 `savedOrders` 失败，补齐存储端口观察后 6 页 / 89 断言通过 |
| `485b1bb` | 可信核验器按清单逐项读取断言下限，并校验总数下限 | Python 负例证明少跑断言、跨页挪用断言即使总用例齐全也被拒绝 |
| `89217c1` | 删除 1 条重复集成用例，收敛 3 处重复片段 | 每个被删断言都有规格页或固定回归的同一破坏拦截证据，见[覆盖对照](transaction-spec-coverage.md#203-同一破坏的对账) |
| `ab8f1eb` | 移除 Lua 结果缓存、`test quick` 跳过路径与动态耗时缓存权重 | `shard_runner_test.lua` 证明默认全量复跑再次执行相同用例、不写缓存，分片只取固定权重 |
| `ab8cfe8` | 撤下旧 `scope`、`static-and-native`、`unit` 矩阵与路由脚本 | 工作流静态契约、六车道与计划核验只保留唯一 `gate` 汇聚 |

## 2. 切换前后全量双跑

切换前基线在 `a11c48d` 实跑。首次原生分片超过 120 秒超时，按失败处理，未纳入成功样本；同提交重新执行后两运行器结果一致：

| 提交 | 命令 | 成功 / 失败 / 错误 / 待决 | 墙钟秒 |
|---|---|---|---|
| `a11c48d` | `lua tools/cli.lua test full --no-cache --compact` | 928 / 0 / 0 / 0 | 90.92 |
| `a11c48d` | `busted --run=full` | 928 / 0 / 0 / 0 | 249.36 |

切换后在 `ab8cfe8` 对双边各采两个冷样本和两个热样本。双跑每次串行执行 `full --no-cache` 与 `busted --run=full`；热样本只是相同环境重跑，不允许靠跳过用例或结果缓存提速：

| 提交与状态 | `full --no-cache` 秒 | `busted --run=full` 秒 | 双边总计秒 | 双边成功数 |
|---|---:|---:|---:|---|
| `ab8cfe8` 冷 1 | 83.646 | 129.412 | 213.058 | 914 / 914 |
| `ab8cfe8` 冷 2 | 72.434 | 138.512 | 210.946 | 914 / 914 |
| `ab8cfe8` 热 1 | 84.657 | 113.743 | 198.401 | 914 / 914 |
| `ab8cfe8` 热 2 | 79.723 | 177.712 | 257.434 | 914 / 914 |

切换后冷跑 P50/P95 为 210.946 / 213.058 秒，最慢单项 `busted` 138.512 秒；热跑 P50/P95 为 198.401 / 257.434 秒，最慢单项 `busted` 177.712 秒。热样本 P95 高于冷样本，说明当前主机负载波动大于 OS 文件缓存收益；不以热标签替代冷跑，也不跨提交混算分位数。

## 3. 覆盖等价与定向变异

删除与收敛只发生在已有同错证据的重复断言上。旧的四个过滤用例在隔离副本中先各通过 1 项，再应用同一业务破坏并要求原断言失败；随后以新规格和固定回归复核：

本节榜单对账记录 #203 当时 `OrderedDataStore` 双写实现的历史证据；后续已迁移为自定义存档写入与平台内嵌榜读取，当前榜单守卫与变异锚点见 [覆盖对照](transaction-spec-coverage.md) 与 `tools/agnesse/scenarios.py`，历史实测不作为当前实现证据。

| 收敛对象 | 旧用例在同一破坏下的实测 | 新业务规格拦截 | DST 固定回归拦截 |
|---|---|---|---|
| 榜单源值重加与补写后投影重写 | 旧断言分别在源值、投影处由 `1` 变 `2` | 双写守卫 `if false then` 使 `LEADERBOARD-SOURCE-ONCE` 的累计值由 `7` 变 `8`；单改投影发布值使页面失败 | `leaderboard-retry` 分别以 `expect:source-once:lifetime`、`expect:published:score` 退出 1，实测均为 `8` |
| 两种付费复活共享互斥槽 | `purchase_interleaving_test.lua:488` 的面板数由期望 `4` 变 `5` | `PAID-REVIVE-SINGLE-PANEL` 由 `1` 变 `2` | `paid-revive-exclusive` / `expect:one-panel:panels`，实测 `2` |
| 已付款后的后序订单仍被判定超时 | `purchase_interleaving_test.lua:547` 的冲突回执数由期望 `1` 变 `2` | `PURCHASE-PAID-QUEUE-C-CONFLICT`：`C:false:conflict` 变为 `B:false:purchase_timeout` | 本项为 #196 既有规格覆盖 |
| 旧付款越世代或会话触发复活 | 整条迟到付款用例中复核记录数由期望 `1` 变 `0` | `STALE-REVIVE-KEEP-REJECTED`：`OLD-K:keep_revive:false:invalid_state` 变为 `OLD-K:keep_revive:true` | `paid-revive-old-generation` / `expect:generation-rejected:revive_result` 与 `paid-revive-old-session` / `expect:session-rejected:revive_result` 均实测 `OLD:keep_revive:true` |

原榜单集成用例没有拦截“只绕过 `ex` 的 `UNKNOWN` 写后超时源值重加”变异，说明旧片段并不比新规格更强。该变异现由 `LEADERBOARD-SOURCE-ONCE` 与 `expect:source-once:lifetime` 拦截；因此不把它声称为旧用例的等价替换，而是记录为补齐后的强覆盖。其余混合断言留在 `purchase_interleaving_test.lua`，只撤下已由规格与固定回归双重覆盖的片段。

定向变异由 `python tools/agnesse/run.py mutate --out evidence/203/mutation` 生成隔离副本，共 10 个：AgNesse 5 个与 DST 5 个全部命中精确失败标识与实测值。上述旧断言实测来自 `a11c48d` 的过滤运行；本地证据位于被忽略的 `evidence/203/`，其中 `mutation.log` 记录 10 项命中，`double.json`、`projection.json` 与 `leaderboard-source-mutant.log` 保留榜单分支对账。旧断言输出没有另存为独立文件，不能替代新规格、固定回归和工作流契约的已落盘证据。

### 3.1 可回放反例与缩减

- 示例轨迹 `docs/examples/dst_failure.json`（种子 197）：原轨迹 4 个事件、`choices` 长度 5，回放同样以 `expect:twice:SIZE` 退出 1，实测 `SIZE=1`，期望 `2`。缩减后为 3 个事件、`choices=[1,1,1]`，失败标识与实测值不变，见 `evidence/203/minimal.json`。
- 定向变异“账号落账只确认一次”的轨迹（种子 20102）：原轨迹 22 个事件、`choices` 长度 17，回放同样以 `expect:account-once:SIZE` 退出 1，实测 `SIZE=2`，期望 `1`。缩减后为 4 个事件、`choices` 长度 4，失败标识与实测值不变，见 `evidence/203/account-minimal.json`。该轨迹来自故意破坏的隔离副本，不是产品缺陷，不回灌固定种子。

## 4. 固定环境与性能实测

环境为 Windows 11 26220、AMD Ryzen 5 5500（12 逻辑线程）、Python 3.12.10、Lua 5.4.6、Busted 2.3.0、`emmylua_check` 0.25.1、Temurin JDK `21.0.13.1+2`。`SE_AGNESSE_CACHE=D:/dev/github/se194-deps`，`JAVA_HOME=D:/dev/github/se-cannon100/.toolcache/java/jdk-21.0.13.1+2` 只读。固定工具链位于同一工作树，同机共享资源，未独占 CPU。墙钟按外层进程计秒，小样本采用近秩分位数，最慢项取全部样本中的单项最大值；并发阶段不可直接相加。

复现命令：

```text
python tools/verify_bench.py edit --path server/gate/purchase.lua --samples 3 --output evidence/203/edit.json
python tools/verify_bench.py precommit --path server/gate/purchase.lua --samples 3 --output evidence/203/precommit.json
python tools/verify_bench.py dual --samples 2 --output evidence/203/dual.json
```

冷跑禁用结果复用，热跑先预热一次并保持输入不变。编辑与提交前目标路径均为 `server/gate/purchase.lua`：

| 场景与提交 | 状态 | n | P50 秒 | P95 秒 | 最慢项与最大秒 |
|---|---|---:|---:|---:|---|
| 编辑 `ab8cfe8` | 冷 | 3 | 13.532 | 14.626 | `tests/native/lint_test.lua` 12.359 |
| 编辑 `ab8cfe8` | 热 | 3 | 1.190 | 2.169 | 计划与输入准备 1.375 |
| 提交前 `ab8cfe8` | 冷 | 3 | 14.378 | 14.502 | `tests/native/lint_test.lua` 13.265 |
| 提交前 `ab8cfe8` | 热 | 3 | 2.199 | 2.233 | 计划与输入准备 1.578 |
| 全量双跑 `ab8cfe8` | 冷 | 2 | 210.946 | 213.058 | `busted` 138.512 |
| 全量双跑 `ab8cfe8` | 热 | 2 | 198.401 | 257.434 | `busted` 177.712 |

热编辑 P95 2.169 秒满足 3 秒目标，热提交前 P95 2.233 秒满足 15 秒目标；两者仍受全仓静态扫描与主机负载影响，不保证每次冷启动都命中。冷提交前会重付静态全仓扫描成本，P95 14.502 秒不是热目标。全量双跑每次执行完整 914 项，热样本没有跳过。

## 5. 六车道本地复核

在 `ab8cfe8` 以 PR 目标主线基线 `08e0898...HEAD` 重算计划并按证据车道执行，日志位于被忽略的 `evidence/203/ci-ab8cfe8/`，汇总见 `evidence/203/lanes.log`。六条车道退出码均为 0：

| 车道 | 秒 | 结果 |
|---|---:|---|
| `plan` | 19.848 | 静态 4 组 / 59 项，含 EmmyLua |
| `unit` | 20.459 | 59 文件 / 626 项 |
| `agnesse` | 8.332 | 6 页 / 89 断言 |
| `fixed` | 4.959 | 10 条种子 / 70 断言 |
| `special` | 37.349 | 10 个定向变异全部命中，10/10 |
| `deep` | 162.028 | DST 1 组 / 128 断言（预算 64、640 步）；集成 18 文件 / 126 项；负载 1 文件 / 22 项；传输 11 项 / 115 项 |

全量清单对账为 Lua 89 个文件 / 914 项，与双运行器一致；AgNesse、固定种子、Python 工具测试与能力探针单列，不混入该数量。核验器的本地审计仍列出待核验 L4 档位 `core`、`pointer`、`quick`，因此离线六车道通过不等于 `gate` 通过。

## 6. 终态移除与保留

移除：

- Lua 结果缓存实现、`.toolcache` 结果读取与写入、由旧结果驱动的跳过路径；删除 `tests/native/test_cache_test.lua` 7 项测试。`test quick` 车道撤下；`--no-cache`、`--fresh` 仅保留为兼容参数。分片权重不再取历史成功耗时。
- `.github/scripts/ci-scope.ps1` 与旧 `scope`、`static-and-native`、`unit` 作业矩阵；删除 `tests/native/ci_gate_contract_test.lua`，裁掉 `ci_scope_test.lua` 中只验证已删脚本、旧输出字段与旧路由的 5 项。
- `purchase_interleaving_test.lua` 的整条重复迟到付款用例和三处重叠断言；`host_persistence_queue_test.lua` 的单账号源值与补写后投影重复断言。原文件其余 23 项集成用例保留。双轴评审集中修复后，`purchase_interleaving_test.lua:488` 已补回三种升级同时开窗期间第二模式付费复活被拒绝的组合断言，见第 8 节。

保留：

- 专用检查：Luacheck 与静态契约、仓库契约、UI 契约守卫、EmmyLua，以及工具、设备、部署、性能、真实传输、JVM/Slim 桥接和 DST 专用检查。
- 分片与范围：`--scope`、`--shard`、`--jobs`、固定权重与字节回退、空桶与完整性校验；含 `shard_runner_test` 时默认限制并行度并保留失败日志。`fast`、`native`、`unit`、`integration`、`full` 等核心入口继续可用。
- 路由与计划：`tools/ci_scope.lua` 只负责路径分类与范围，`tools/verification.lua` 统一生成计划，`tools/verify.py` 按项执行；`route` 只含 `scope` 与 `reason`，不代替计划清单。
- 必需门禁：工作流仅保留 `plan`、`rules`、`agnesse`、`fixed`、`special`、`deep` 与唯一 `gate`。`gate` 禁止 `continue-on-error`、`set +e`、缓存动作和旧 `needs.scope.`，保留可信核验器缺失时拒绝及 `SE_TRUSTED_VERIFIER` 校验。
- 断言下限：AgNesse 与固定回归逐项下限来自可信检出清单，跨页或跨种子挪用断言不能补偿，总数不足仍失败。

## 7. 限制与未决

- 切换前托管 CI #214（run `52693767073`，`a11c48d`）据主代理通知有 12 个作业通过，覆盖原检查与六车道；唯一阻断是 Stage 3 在主线找不到 `trusted/tools/verification_gate.py`。这是切换前证据，不是 `ab8cfe8` 或文档提交的远端独立核验。主线缺失核验器时保留拒绝规则，不由候选工作树自签，也不修改 GitHub 设置绕过。
- 管理员独立引导、`SE_TRUSTED_VERIFIER` 配置、可信工作流与核验器复核尚未提供；候选分支的托管结果、独立核验与分支保护检查仍待外部完成。本分支未推送、未并入目标分支，不宣称已合并或上线。
- 本地验证计划要求 `quick`、`core`、`pointer` 三个 L4 档位，但没有真实编辑器探针、前台输入或独立实机回执与授权；`matrix` 未被本次计划要求。没有实机验收结论。
- 切换前首个原生分片在 120 秒预算内超时，说明全量原生阶段在主机负载下存在超时风险；未放宽超时，重跑成功单独记录。
- 全量双跑、基准与六车道证据对应 `ab8cfe8`；双轴评审集中修复后的最新双跑证据对应 `f2924d6`（见第 8 节），随后仅做文档同步，不重复用纯文档提交采样，避免把不同提交时间混算。
- 双轴评审集中修复未执行管理员引导、`SE_TRUSTED_VERIFIER` 配置、托管 CI 或实机授权；本分支未推送、未并入目标分支。修复触及受信任执行入口和实机工具闭包，按新的 Stage 3 规则候选本身须经受保护 `ci-verifier` 独立复核后才可由 `gate` 采信，不能宣称远端闸口已通过或实机档位已获授权。

## 8. 双轴评审集中修复后的复核（task/194-review-fix）

在 `integrate/spec-194`（`b5cb44c`）派生的 `task/194-review-fix` 完成双轴评审修复，按小步提交保留每项红绿证据。本机在 `f2924d6` 实跑：

| 验证项 | 结果 |
|---|---|
| `python -m unittest discover -s tests/verification` | 31 项通过 |
| `python -m unittest discover -s tests/agnesse` | 8 项通过 |
| `python tools/agnesse/run.py check` / `run` | 6 页通过 / 89 断言，逐页明细与清单逐项匹配 |
| `lua tools/dst.lua fixed` | 10 条种子通过 / 70 断言 |
| `lua tools/cli.lua emmylua` | 门禁通过，0 条存量诊断 |
| `lua tools/cli.lua test full --no-cache --compact` | 920 成功 / 0 失败 / 0 错误 / 0 待决（87.94 秒） |
| `busted --run=full` | 920 成功 / 0 失败 / 0 错误 / 0 待决（138.438 秒） |

本次修复范围与边界：

- Stage 3 的 `gate` 逐字节核对 `test.yml`、`verify-lane`/工具链 Action、计划器、执行器、AgNesse 运行器与校验器、`dst.lua`、夹具等全部受信任执行入口和校验器，候选相对可信检出的任何未审计差异均被拒绝；改动执行器须走受保护 `ci-verifier` 引导版本审计，不静默采信候选执行器。
- 可信核验器对 AgNesse 与固定回归的逐页/逐种子明细做精确集合与各自断言下限校验，拒绝缺失、重复、多余、单项未通过、单项少断言及汇总与逐项不符；工作流 `gate` 作业的 PowerShell 变量绑定与 `jobs.json` 构造已由端到端负例覆盖。
- 实机回执把实机工具入口纳入静态传递依赖闭包，拒绝缺失/空白 `sdk_version` 及未完成窗口（`runWindowComplete == false` 或 `windowComplete == false`）；`tools/verification.lua` 直接复用逐档位闭包作为档位路由单一真源。
- DST 合法输入在场景驱动内抛出运行期异常时保留异常前轨迹与稳定 `failure_id` 并可回放；补回升级并存期间双付费复活互锁组合断言；补齐暂存守卫、AgNesse 独立失败信号与冷跑回执三处变异回归；清理重复计划逻辑、`isolated_environment` 源码形状匹配与 L1 真实仓库依赖扫描。
- 以上仅为本地离线与静态证据；管理员引导、远端 `gate` 执行、实机授权和 `SE_TRUSTED_VERIFIER` 配置仍未完成，不因本次修复而宣称已上线或已获实机验收。
