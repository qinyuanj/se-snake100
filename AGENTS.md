# se-snake100

蛋仔派对世界版百人贪吃蛇大战地图 Lua 源码。

- 三端边界。`common/` 放零引擎依赖的内核与协议。`server/` 放权威逻辑与宿主适配。`client/` 放视图与宿主适配。`data/` 和上游镜像 `common/packages/spoke/` 只读。
- 编码或 Standards 审查时读 [代码标准](CODING_STANDARD.md)。机械契约见 `tests/native/lint_test.lua` 与 `tests/native/repo_contracts_test.lua`。
- Lua 兼容性。引擎与 `editor-cli code validate` 均不支持 `goto` 和 `::label::`，`common/`、`server/`、`client/` 的一方 Lua 禁用这两种语法。
- 编辑器工具。根目录 `eggy.json` 仅供判型。直接调用 `editor-cli code ...` 时，用 `--workspace` 指向 `.eggy-workspace` 文件中的宿主路径（否则报 `CODE_BINDING_INVALID`）。仓库 CLI 子命令见 `lua tools/cli.lua --help`。
- 思考、回复、注释与文档使用中文。代码标识符、文件名与命令保留英文。

## 测试金字塔与验证门禁

> **现状与目标**：当前实际执行仍按下文六层 L1–L6、`lua tools/cli.lua test` 与现行 CI 工作流运行；[ADR-0007](docs/adr/0007-multi-dimensional-verification-and-device-fast-loop.md) 与[测试金字塔与验证门禁（目标规范）](docs/testing-pyramid.md) 已确立向 L0–L4 多维验证、AgNesse 可执行业务规格、确定性模拟测试与实机回执迁移的目标，实施追踪 [Issue #194](https://github.com/qinyuanj/se-snake100/issues/194)。迁移完成前，命令、门禁与分层编号以本节的现行规则为准，不得把目标规范当作已上线门禁。

测试按六层真实隔离粒度组织，每层边界由 `tests/native/repo_contracts_test.lua`（`G1–G5`）机械校验：

| 层级 | 目录 / 载体 | 依赖与预算约束 |
|---|---|---|
| **L1 静态与架构契约** | `tests/native/`（`lint_test`、`repo_contracts_test`、`ui_contract_guard_test`） | 只读源码扫描与配置加载；100% cacheable（兼容标准仓与 worktree `.git` 索引） |
| **L2 纯规则单测** | `tests/unit/snake/` 纯规则文件 | 仅 `common/*` 或无宿主纯函数；单文件 ≤ 300ms |
| **L3 单模块行为单测** | `tests/unit/snake/` + `tests/native/` 纯工具单测 | 单端单模块，零子进程（`G1`）、零跨端 `server`↔`client`（`G2`）、零 `full_room`/双端宿主（`G3`）、零源码目录扫描（`G5`）；单文件 ≤ 2,500ms（存量债务登记于 `tools/test_pyramid_baseline.txt` 只减不增棘轮，`G4`） |
| **L4 跨模块宿主与整房集成** | `tests/integration/` | 允许 `FakeHost`/`Host`/`Bootstrap`/`FullRoom`/双端联调；单测已覆盖的纯状态机组合不在此重复穷举，保留端到端接线与跨模块不变量 |
| **L5 工具子进程与传输集成** | `tests/native/` 子进程测试与 `tests/native/slow/` | 允许外部子进程与临时目录 IO；含 `shard_runner_test` 时自动限流 `jobs <= 2` 消除并发假红；工具链零改动时本地跳过 |
| **L6 实机试玩 Smoke** | `lua tools/cli.lua smoke`（`client/test/ui/`） | 仅验证离线假宿主无法覆盖的真实引擎/平台真相 |

测试按四级阶梯选用：

1. **日常极速与本地 `pre-commit`**：`lua tools/cli.lua test quick --compact`（`pre-commit` 同时执行 `lua tools/cli.lua emmylua`）。仅运行受改动影响的 L1–L3 轻量测试；工具链（`tools/`、`.github/`、`tests/native/`、`tests/support/` 与根配置）零改动时跳过已通过的 L5 子进程测试，有改动则自动 Fail-Closed 补跑；重型 L4 `tests/integration/` 下放至本地按需与 PR CI。
2. **重集成 / 工具全检**：`lua tools/cli.lua test integration --compact`（专跑跨模块宿主与整房集成）；改动 `tools/` 或需含 L5 时跑 `lua tools/cli.lua test fast --compact` 加 `lua tools/cli.lua emmylua`。
3. **全量双运行器**：PR 合并前或大改后分别运行 `lua tools/cli.lua test full --no-cache --compact` 和 `busted --run=full`。两边的 failure、error、pending 必须为零，successes 总数必须一致。CI 范围路由（`tools/ci_scope.lua`）由静态依赖闭包自动推导单端归属，不再手工维护白名单。
4. **实机试玩冒烟（按改动面分层触发）**：纯逻辑改动免跑；涉及 `client/gate`、`server/gate`、资产或 UI 布局的 PR 合并前跑 `smoke --tier quick`，按需加跑 `core`（玩法/特效）或 `matrix`（UI 多画幅）；`pointer` 仅在改动输入/窗口交互或发版验收时人工前台触发。

- **变异测试**通常在集成阶段按需运行。决定是否运行前，先明确要检验的用例和它应捕获的回归，权衡收益与成本。执行时选用最小的非等价变异，确认目标用例在原版通过，并在变异后因预期断言失败。

## 测试设计与审计

- **公开接缝与纯用例单测**。行为测试默认通过 `*/api.lua` 公开接口（状态用只读快照或副本）或宿主端口观察结果；Clean Architecture Level 3 纯用例模块（如 `server.gate.persistence`、`server.gate.purchase`、`server.gate.goods_catalog`）允许经受控 owner harness（`tests/support/server_gate_harness.lua`）编写亚秒级 L3 状态机单测，但不替代门面端到端冒烟。禁止新增仅供测试的生产导出、内部状态 getter、手工步进包装或 `options` 注入点。
- **支撑层零跨端污染**。`tests/support/` 供客户端复用的基础替身（如 `fake_host.lua`）严禁顶层依赖 `server/*` 或 `client/*`，服务端商品目录由 `tests/support/host_test_helpers.lua` 按需注入。`SUPPORT_DEEP_REQUIRE_ALLOWLIST` 与 `UNIT_FACADE_WHITELIST` 只允许精确文件和模块，既有豁免只可收窄。
- **缺陷回归最低层落点**。修复缺陷时，回归断言优先落在理论最低可拦截层（可 L1 静态拦截不下放 L3，可 L3 纯状态机拦截不下放 L4 满编房间，仅真实引擎/平台真相留 L6）。
- **只读代理断言**。按 `tests/native/helper.lua` 的物化语义比较代理与明确期望。原始键为空且 `__metatable=false` 时，`next` 和未包装的深比较会把代理当作空表。避免 `nil == nil` 让断言空转。`__pairs` 不得通过 `next, backing, nil` 泄漏底表。探测 `pairs` 返回的 table 类型 `state` 时，只用普通赋值配合 `pcall`，确认写入报错或未生效，并断言枚举与代理均无残留污染。
- **公开运维 API**。按运维职责和文档契约判断接口去留。保留 `server/gate/api.lua` 中 `Host` 的档案重载 `load_account`、待决补写 `retry_pending_purchase` 和 `retry_pending_leaderboards`、榜单广播刷新 `refresh_leaderboard`，以及排障查询 `get_account_status` 和 `get_account_errors`。这些接口对应 [Issue #61](https://github.com/qinyuanj/se-snake100/issues/61) 的 User Story 9。

## Agent skills

### Issue tracker

读取或维护 `qinyuanj/se-snake100` 的 GitHub Issues 时，用 `gh` 并参阅 [Issue 操作约定](docs/agents/issue-tracker.md)。

### Triage labels

处理 Issue 分诊时查阅 [标签映射](docs/agents/triage-labels.md)。

### Domain docs

核对领域术语或架构决策时，按 [领域文档约定](docs/agents/domain.md) 查阅 [术语表](GLOSSARY.md) 和相关 [ADR](docs/adr/)。
