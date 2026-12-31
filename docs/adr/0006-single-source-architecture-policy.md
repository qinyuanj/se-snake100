---
status: accepted
---

# 0006：单真源 Clean Architecture 架构策略与零漂移守卫

[ADR-0003](0003-module-directory-layout.md) 确立了三端 7 个按战场职责命名的深模块与 `*/api.lua` 门面，但原有根目录 `policy.edn` 未声明层级或排除规则，且 `tests/native/repo_contracts_test.lua` 仅依靠 5 条黑名单 `FORBIDDEN_MODULE_EDGES` 拦截已知反向边，无法拦住新增未归类目录、薄入口跳层、gate 纯用例越界、包级命名空间投影环，也未与 `dsh-uml-viewer` 产出的 IR 边集自动对账。本 ADR 在完整保留 ADR-0001 至 ADR-0005 核心决策（三端边界、深模块门面、热路径零分配 JUD-2、Spoke 双轨白名单与双宿主 SE 全局边界）的前提下，确立本仓可机检、零漂移的单向依赖架构治理机制。

## 决策

### 1. 保持 7 深模块物理目录，采用 B3-b 6 层单向模型

不重排物理目录，以 `tools/arch_policy/levels.edn` 为唯一层序真源（由内向外 6 层，内层优先 rank `0..5`）：

```edn
{:levels [[:common.arena_rules]
          [:common.arena_messages]
          [:server.arena :client.arena_view :client.arena_panels]
          [:server.gate.goods_catalog :server.gate.persistence :server.gate.purchase
           :client.gate.channel :client.gate.input]
          [:server.gate :client.gate]
          [:server.main :client.main]]}
```

- **仅在真实信任边界深化模块内分层**：仅将双 `gate` 中零引擎全局的纯用例/通道（L3）与含 SE 引擎全局的宿主总装配及门面（L4）分离；不对 `server/arena`、`client/arena_view`、`client/arena_panels` 强加文件级 `:levels`（实测会触发 `*.api` 门面挤压并带来高维护摩擦与新增纯文件漂移风险）。
- **不强造 `substrate`**：`common/packages/spoke` 受 [ADR-0005](0005-spoke-dual-track-and-import-whitelist.md) 严格白名单限制，不可设为全域 `substrate`；`common/arena_rules` 属业务领域内核，保持普通 L0。
- **放弃通用邻层跳层限制（`allowed_hops = 1`），采用显式 `forbidden_dependency_rules`**：实测全仓 37 条 `hop > 1` 生产边均为正当跨层依赖（读写共享规则/协议及宿主装配领域模块）；真正有害的跳层与同层耦合通过 14 条显式禁向规则封禁（三端互禁、薄入口 `main` 仅挂 `gate`、双 `gate` 纯用例禁直连战场核心或 UI、模块单向护栏与客户端 `arena_view <-> arena_panels` 双向隔离）。

### 2. 消除客户端唯一横向耦合（`color_panel -> arena_view.api`）

- 延续 `CODING_STANDARD.md` JUD-1：12 色 RGB 配色表属客户端视觉呈现数据，保留在 `client/arena_view/visual_config.lua`，不上移至 `common/arena_rules`。
- `client/arena_panels/color_panel.lua` 移除对 `client.arena_view.api` 的 `require`，改为在 `ColorPanel.new(factory, options)` 构造期接收并校验 `options.palette`，由同时持有两模块门面的 `client/gate/bootstrap.lua` 装配注入；预生成 `confirmed_text` 维持 `Update`/`Relayout` 零表分配与零字符串拼接（严守 JUD-2 与 `UI_INPLACE_REFLOW_FILES` 守卫）。

### 3. 单真源投影、扫描口径对齐与自动 IR 全等对账

- **双文件分工防双真源**：`tools/arch_policy/levels.edn` 独占层序与同层分组；`tools/arch_policy/policy.json` 声明多源（`client`/`common`/`server`）、`exclude: ["packages", "_trigger", "test"]`、`foreign: ["common.packages.spoke"]`、14 条 `component_rules`、14 条 `forbidden_dependency_rules` 与 `allowed_cycles: []`，并由编译器硬禁止在 JSON 中残留数字 `layer`、强制组件集合双射。
- **扫描口径 0 差集**：生产架构图精确覆盖 51 个生产 Lua 文件（7 深模块 + 两端 `main.lua`），排除 `packages`、`_trigger` 与 `client/test`；9 条生产指向 `common.packages.spoke.api` 的边统一折叠为单一 `:foreign` 节点 `:common.packages.spoke`；`uml-quality.json` 的 `standardTools.exclude` 同步追加 `"client/test"`。`client/test/ui/`（9 文件）在 `repo_contracts_test.lua` 中继续作为独立试玩边界接受 SE 沙箱、门面与零环检查，并禁止任何生产模块反向依赖 `client/test/`。
- **四分区 `policy.edn` 语义防漂移**：根目录 `policy.edn` 由 `tools/arch_policy` 投影校验，支持忽略空白/注释/顶层键序及**嵌套 map 键序**（适配多根 `:sources`），允许自由编辑 `:proposals` 与 `:omit`，限制 `:out` 落于 `docs/uml/`，闭世界拒绝未知顶层键。
- **补齐 `dsh-uml-viewer` 盲区与自动对账**：在 `tests/native/repo_contracts_test.lua` 中统一校验未归类孤儿模块、层逆向、显式禁向与跳层、11 个命名空间视图的投影环（Tarjan SCC + 小图 MFAS / 大图 Eades + BFS）、以及 7 个公开门面的精确导出键集合；当本机可用 `uml-viewer` 时自动执行 `uml-viewer ir policy.edn` 并逐项对账内部节点集、`:foreign` 节点集、每节点 `:level`、全部边集、零 `:violating true` 与零 `:inheritance`。

### 4. 双宿主不拆物理文件并收紧 `.luacheckrc` 冗余白名单

- `server/gate/host.lua` 与 `client/gate/bootstrap.lua` 保持原有单文件位置，继续维持 [ADR-0003](0003-module-directory-layout.md) 的两文件引擎全局边界。
- 清理 `.luacheckrc` 中 7 项实测未使用的引擎全局授权：`server/gate/host.lua` 收紧为 `DataStoreGetOptions, Enums, RemoteEvent, game`（移除 `CFrame, Color, Color3, RaycastParams, Vector2, Vector3`；`DataStoreGetOptions` 仅用于构造禁用旧缓存的 `GetAsync` 选项）；`client/gate/bootstrap.lua` 移除 `RaycastParams`；并在 `tests/native/lint_test.lua` 与 `repo_contracts_test.lua` 补充回归负例防回流。

## 后果

- 调整架构层序或增删模块时，只需修改 `tools/arch_policy/levels.edn` / `policy.json` 并同步 `policy.edn`，门禁与 UML 视图即刻保持零漂移。
- 直接构造 `UiKit.ColorPanel.new(factory, options)` 的调用方（含单测）必须显式传入 `options.palette`，缺省或格式非法将在构造期立即失败。
- 后续若需将 `client/gate/bootstrap.lua` 拆出独立适配器子模块，仅需落在 `client/gate/`（自动归入 L4 宿主层）并按 JUD-2 保持标量契约与构造期预绑定，不破坏本 ADR 的 6 层模型。
