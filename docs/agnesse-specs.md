# AgNesse 业务规格

本页记录 [L2 业务规格](testing-pyramid.md) 的独立入口。提交前按计划执行，CI 由 [Stage 1](verification-plan.md) 执行，Stage 3 独立核对。当前 7 页 / 106 断言，**不计入 Lua 用例数**。#203 补齐挂起付款恢复后的订单落档顺序；榜单迁移后复活榜页补充归档成功后的本地累计断言，旧用例收敛边界与变异证据见[覆盖对照](transaction-spec-coverage.md)。

## 安装与运行

前置条件：JDK 21、Python 3.10+、Lua 5.4.6，以及当前 Lua 能加载的 `luassert` 与 `dkjson`。Windows CI 既有的 Lua 工具链已随 Busted 提供 `luassert`，并锁定 `dkjson` `2.11-1`；本地缺失时可运行 `luarocks --lua-version 5.4 install busted 2.3.0-1` 和 `luarocks --lua-version 5.4 install dkjson 2.11-1`。不改装仓库的 Lua 工具链，不需要 SE 编辑器或常驻 Wiki。

从新检出的 Windows 工作树根目录（PowerShell）：

```powershell
if ($env:JAVA_HOME_21_X64) { $env:JAVA_HOME = $env:JAVA_HOME_21_X64 }
# 本机也可将 JAVA_HOME 指向已安装的 JDK 21；此处仅在 GitHub runner 自带目录时覆盖。
if ($env:JAVA_HOME) { & "$env:JAVA_HOME/bin/java.exe" -version } else { java -version }
lua -v
if ($env:RUNNER_TEMP) { $env:SE_AGNESSE_CACHE = Join-Path $env:RUNNER_TEMP 'se-agnesse' }
# 本机多个工作树可共用 $env:SE_AGNESSE_CACHE = 'D:/dev/github/se194-deps'
python tools/agnesse/run.py install
python tools/agnesse/run.py check
python tools/agnesse/run.py run --out evidence/agnesse
python tools/agnesse/run.py capabilities --out evidence/agnesse
python tools/agnesse/run.py mutate --out evidence/agnesse
python -m unittest discover -s tests/agnesse
```

CI 若将多条 `python` 命令放在同一个 PowerShell 步骤，需启用 `$PSNativeCommandUseErrorActionPreference = $true` 和 `$ErrorActionPreference = 'Stop'`，或检查每条命令的 `$LASTEXITCODE`；后续命令的成功不得覆盖先前失败。

Linux 使用同一入口，把 `python` 换成 `python3`，并令 `JAVA_HOME` 或 `PATH` 指向 JDK 21；Lua 名为 `lua5.4` 时可以 `export SE_AGNESSE_LUA=lua5.4`。运行入口会把启动它的 Python 解释器传给 AgNesse，所以无需另装 `python` 别名。

`install` 校验[官方源码归档](https://github.com/unclebob/agnesse/tree/13961544a8352622a6d740254d67efbeba3da14c)的 SHA-256，然后用其 Gradle Wrapper `9.9.1` 构建 standalone jar，并从**同一提交**安装官方 Python Slim。`20261120` 发布标签还没有这个 Python Slim 实现；不能混用该发布包和后续 Slim。首次安装需要访问 GitHub、Gradle 分发/插件服务和 Maven Central；TLS/网络失败不会发布半成品，可重跑 `install`。已安装的运行时离线复用，不会在 `run` 时隐式安装。默认缓存为 `%LOCALAPPDATA%/se-snake100` 或 `${XDG_CACHE_HOME:-$HOME/.cache}/se-snake100`；`SE_AGNESSE_CACHE` 可覆盖。可缓存命令打印的 `agnesse-<完整提交>` 目录；发布过程只在构建成功后原子放入最终目录。上游 jar 的构建日期标签会变化，锁版依据是源码提交与归档校验值，而非 jar 的日期标签。

## 规格与审查

- [购买交错页](../specs/agnesse/ReviveShop/PurchasePaidQueue.md)承载 `PURCHASE-PAID-QUEUE`，归属复活商城。新链路的业务期望只写在规格页；[Lua 夹具](../tests/support/agnesse_purchase.lua)经 `Host`、公开指令、支付回调、档案存储端口和已发送的回执观察业务，不读取购买模块私有状态。
- `run` 默认执行所有已登记页面，包括 `persistence`（档案补写、回调双序、复活榜）与 `paid-revive`（互斥、旧世代、旧会话）。[交易夹具](../tests/support/agnesse_transaction.lua)复用 [DST 隔离宿主](../tests/support/dst_host.lua)，不从种子复制业务规则。
- `check` 不启动 JVM：检查[清单](../specs/agnesse/manifest.json)、必要页面、类型、启用状态、业务域、断言下限和关键断言标识。`run` 再核对实际执行页面、断言数与进程状态；空断言、空套件、忽略、异常、超时和桥接中断不得返回成功。结果单列为 AgNesse 规格页数和断言数，并输出逐页实测明细（稳定页标识、状态、实际断言数）供 Stage 3 逐项核对。
- 评审规格改动时分别查看 `specs/agnesse/`（操作、期望、断言下限）、`tools/agnesse/fixtures.py` 与 `tests/support/agnesse_purchase.lua`（夹具映射）、`tests/agnesse/pages/`（能力探针的试验次数、种子、线程和步数）。重写期望、更换夹具或缩减预算都在普通 Git 差异里，不经生成或缓存隐藏。断言等义性不能由静态守卫证明，放宽语义须独立评审。
- Python 壳调用上游 `slim.main()`，不实现 Slim 协议。每个 Slim 进程持有一个 Lua 子进程；每次构造场景时释放上个宿主和挂起协程，重置随机种子、玩家、时钟和假宿主。管道按请求 ID 关联回复，不持写锁等回复；两条 lane 的 rendezvous 证明第二个调用能在第一个返回前到达 Lua。Lua 侧是协作式调度，不声称 Lua 在多个 OS 线程中执行。
- `capabilities` 通过真实 JVM→官方 Python Slim→Lua 验证脚本、决策、查询、表格、属性和序列表，及符号、异常、复用与隔离。属性反例从 `112` 缩到 `50`；序列从 `open, block, release, release` 缩到 `open, block, release`，仍在 `release` 处失败。锁版 Python Slim 的字符串长度计数与 JVM 对补充平面字符不一致；探针覆盖 BMP 中文，不承诺 emoji 在这版 Slim 上可往返。
- `mutate` 默认跑全域基线，再在各自临时副本中逐个破坏[守卫目录](../tools/agnesse/scenarios.py)中的单一锚点。报告必须命中指定断言及实测差异；新域同时检查 DST 失败标识。其他异常、启动失败或仅有非零退出码都不算捕获变异；运行结束清理副本。

## 验证记录

| 动作 | 理由与结果 |
| --- | --- |
| 先跑旧用例，再在隔离副本对同一守卫施加变异 | 原场景通过；旧用例在第 547 行对应测试中拒绝变异，错误地多出 B 的超时回执。 |
| 先写规格页和探针，再接入夹具 | 缺失 Slim 进程／缺失 `Probe` 的运行确认为红；接入后购买页 12 个断言通过。同进程顺序复用、两个进程并行运行时，各跑两份购买页，全部通过。 |
| 验证拒绝路径与缩减 | 零测试套件的上游 CLI 实际返回 `0`，本入口拒绝；删除、禁用、缺断言、Lua 异常/退出、Slim 中断，以及两种缩减均有回归探针。 |
| 复现实装并收集原始证据 | Windows 使用全新安装目录和 Gradle 缓存起跑（首次 Maven TLS 失败，重试成功）；WSL Ubuntu 24.04 另行构建并通过 `run`、`capabilities` 和 `mutate`。 |
| 定向变异并保留旧门禁 | 新规格因指定标识失败，原工作树的购买实现哈希未变；#196 时 CI 尚未接线，当时保留旧守卫。 |
| 全量 Lua 对账 | `lua tools/cli.lua test full --no-cache --compact` 与 `busted --run=full` 各 886 个成功，零失败、错误或待决；`lua tools/cli.lua emmylua` 通过。锁版上游 Python Slim 另有 22 项单测通过。 |

`--out evidence/agnesse` 保留原始 JSON 和 JVM/Slim 日志；重点看 `ReviveShop.json`、`Bridge.Failures.Shrink.json`、`isolation-sequential.json`、`isolation-parallel.json`、`mutation-baseline.json` 与 `mutation-paid-queue.json`。这是本地离线证据，不是实机回执，不证明完整并发状态空间或 GHA 托管环境的可用性。

本机观测：Windows / Ryzen 5 5500 / Temurin 21.0.13.1 / Python 3.12.10 / Lua 5.4.6。已装依赖，`run` 不写证据、不复用 JVM，连续 5 次为 `3.01、4.11、2.78、2.92、3.91` 秒，P50 `3.01` 秒，近秩 P95 `4.11` 秒。未采集系统冷缓存的分位数；这些数据不代表 CI 时间预算。
