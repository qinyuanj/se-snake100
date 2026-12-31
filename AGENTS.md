# se-snake100

蛋仔派对世界版百人贪吃蛇大战地图 Lua 源码。

- 三端边界。`common/` 放零引擎依赖的内核与协议。`server/` 放权威逻辑与宿主适配。`client/` 放视图与宿主适配。`data/` 和上游镜像 `common/packages/spoke/` 只读。
- 编码或 Standards 审查时读 [代码标准](CODING_STANDARD.md)。机械契约见 `tests/native/lint_test.lua` 与 `tests/native/repo_contracts_test.lua`。
- Lua 兼容性。引擎与 `editor-cli code validate` 均不支持 `goto` 和 `::label::`，`common/`、`server/`、`client/` 的一方 Lua 禁用这两种语法。
- 编辑器工具。根目录 `eggy.json` 仅供判型。直接调用 `editor-cli code ...` 时，用 `--workspace` 指向 `.eggy-workspace` 文件中的宿主路径（否则报 `CODE_BINDING_INVALID`）。仓库 CLI 子命令见 `lua tools/cli.lua --help`。
- 思考、回复、注释与文档使用中文。代码标识符、文件名与命令保留英文。

## 测试金字塔与验证门禁

[ADR-0007](docs/adr/0007-multi-dimensional-verification-and-device-fast-loop.md) 的 [L0–L4 分层](docs/testing-pyramid.md)按隔离粒度划分；目录与运行档位不等于层级。命令、依赖和 CI 复现见[验证计划](docs/verification-plan.md)，切换范围与未决授权见[验收报告](docs/verification-cutover.md)。

| 验证层 | 放置与边界 |
|---|---|
| L0 静态与架构契约 | `tests/native/` 的 `lint_test`、`repo_contracts_test`、`ui_contract_guard_test`；提交前及 CI 加 EmmyLua。 |
| L1 纯规则与单模块 | `tests/unit/snake/` 和纯工具单测。`G1–G5` 守护单测：无子进程、无双端依赖、无 `full_room` 或双端宿主、无源码目录扫描。纯规则单文件 ≤ 300ms，单模块 ≤ 2500ms，`tools/test_pyramid_baseline.txt` 只减不增。 |
| L2 业务验收与短程仿真 | `specs/agnesse/` 规格页与 `specs/dst/` 固定回归，走公开接缝。新反例先回放、缩减再固化；清单断言下限不得缩减。 |
| L3 深度离线与工具集成 | `tests/integration/` 的宿主接线、整房与性能，扩大预算的 DST，真实 CLI 与 `tests/native/slow/` 传输，Python 工具与桥接探针。不要在整房重复穷举单测组合。 |
| L4 SE 实机 | 仅验证离线替身不能证明的引擎或平台事实。按计划核验 [实机回执](docs/device-smoke.md)；`pointer` 必须人工前台，`--no-restart` 热调不可签核。 |

1. **日常**：用 `python tools/verify.py plan` 查看原因，`python tools/verify.py edit` 跑受影响 L0/L1，不启动 JVM。`python tools/verify.py precommit --staged` 另跑 EmmyLua、命中的 L2；暂存内容须与工作树一致。只有 L0/L1 执行器缓存、L2 规格回执可复用。
2. **定向排查**：`lua tools/cli.lua test integration --compact` 跑宿主与整房；`test native` 包含慢传输，`test unit` 包含玩法和集成。支持 `--scope`、`--shard k/N`、`--jobs N`，均实跑，不替代统一计划。
3. **大改或合并前**：串行运行 `lua tools/cli.lua test full --no-cache --compact` 与 `busted --run=full`，要求双方成功总数相同且非零，failure、error、pending 都为零。`python tools/agnesse/run.py run` 与 `lua tools/dst.lua fixed` 分别计数，不加入 Lua 总数。
4. **合并**：CI 通过 `plan`、`rules`、`agnesse`、`fixed`、`special`、`deep` 六条车道验证，不再保留 `gate` 汇聚作业。`tools/ci_scope.lua` 提供静态闭包和路径分类，`tools/verification.lua` 决定必跑、合法跳过及原因。取消或超时均阻断；不得改用候选脚本自证。

- **变异测试**通常在集成阶段按需运行。决定是否运行前，先明确要检验的用例和它应捕获的回归，权衡收益与成本。执行时选用最小的非等价变异，确认目标用例在原版通过，并在变异后因预期断言失败。

## 测试设计与审计

- **公开接缝与纯用例单测**。行为测试默认通过 `*/api.lua` 公开接口（状态用只读快照或副本）或宿主端口观察结果；Clean Architecture Level 3 纯用例模块（如 `server.gate.persistence`、`server.gate.purchase`、`server.gate.goods_catalog`）允许经受控 owner harness（`tests/support/server_gate_harness.lua`）编写亚秒级 L1 状态机单测，但不替代门面端到端冒烟。禁止新增仅供测试的生产导出、内部状态 getter、手工步进包装或 `options` 注入点。
- **支撑层零跨端污染**。`tests/support/` 供客户端复用的基础替身（如 `fake_host.lua`）严禁顶层依赖 `server/*` 或 `client/*`，服务端商品目录由 `tests/support/host_test_helpers.lua` 按需注入。`SUPPORT_DEEP_REQUIRE_ALLOWLIST` 与 `UNIT_FACADE_WHITELIST` 只允许精确文件和模块，既有豁免只可收窄。
- **缺陷回归最低层落点**。修复缺陷时，回归断言优先落在理论最低可拦截层（可 L0 静态拦截不下放 L1，可 L1 纯状态机拦截不下放 L3 满编房间，交错固定回归留 L2，仅真实引擎/平台真相留 L4）。
- **只读代理断言**。按 `tests/native/helper.lua` 的物化语义比较代理与明确期望。原始键为空且 `__metatable=false` 时，`next` 和未包装的深比较会把代理当作空表。避免 `nil == nil` 让断言空转。`__pairs` 不得通过 `next, backing, nil` 泄漏底表。探测 `pairs` 返回的 table 类型 `state` 时，只用普通赋值配合 `pcall`，确认写入报错或未生效，并断言枚举与代理均无残留污染。
- **公开运维 API**。按运维职责和文档契约判断接口去留。保留 `server/gate/api.lua` 中 `Host` 的档案重载 `load_account`、待决补写 `retry_pending_purchase` 和 `retry_pending_leaderboards`、榜单广播刷新 `refresh_leaderboard`，以及排障查询 `get_account_status` 和 `get_account_errors`。这些接口对应 [Issue #61](https://github.com/qinyuanj/se-snake100/issues/61) 的 User Story 9。

## Agent skills

### Issue tracker

读取或维护 `qinyuanj/se-snake100` 的 GitHub Issues 时，用 `gh` 并参阅 [Issue 操作约定](docs/agents/issue-tracker.md)。

### Triage labels

处理 Issue 分诊时查阅 [标签映射](docs/agents/triage-labels.md)。

### Domain docs

核对领域术语或架构决策时，按 [领域文档约定](docs/agents/domain.md) 查阅 [术语表](GLOSSARY.md) 和相关 [ADR](docs/adr/)。
