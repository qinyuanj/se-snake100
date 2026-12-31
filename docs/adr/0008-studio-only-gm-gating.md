---
status: accepted
---

# 0008：GM 纯 `RunService:IsStudio()` 门控与单一源码部署

本 ADR 修订 [ADR-0004](0004-ui-mixed-theme-and-dev-gm-boundary.md) 中关于开发期 GM 开关与部署分叉的决策，并局部更新 [ADR-0007](0007-multi-dimensional-verification-and-device-fast-loop.md) 中 L4 实机回执的运行模式口径。三端边界、`*/api.lua` 单一门面、GM 通道隔离、独立限频以及“GM 只改局内状态”的原有约束保持不变。

## 背景

原方案在 `common/arena_rules/dev_config.lua` 维护编译期常量 `GM_ENABLED = false`，通过 `lua tools/cli.lua deploy --dev` 在宿主副本中改写为 `true`，并在 `smoke` 与实机回执中引入 `--expect-mode dev|prod` 区分双构建。

实际迭代中该方案引入了三类维护与操作负担：

- 同一份源码在仓库与宿主间产生两套构建产物，本地切换 `dev`/`prod` 易引发宿主漂移或误推送风险。
- SE 编辑器试玩本身固定运行于 Studio 环境（`RunService:IsStudio() == true`），原本“实机试玩模拟生产关闭态”依赖人工改写配置，并未验证真实发布运行时的平台环境。
- 所有实机命令、回执闭包与验证计划都被迫携带 `--expect-mode`，扩大工具链复杂度。

## 决策

1. **纯 `RunService:IsStudio()` 运行期门控（fail-closed）**
   - 客户端（`client/gate/bootstrap.lua`）与服务端（`server/gate/host.lua`）各自直接调用引擎 `RunService:IsStudio()` 独立判定是否启用 GM。
   - 仅当 `pcall` 成功且返回值严格等于 `true` 时启用 GM；`RunService` 缺失、方法调用异常或返回非 `true`（含 `false`、`nil`、非布尔值）一律按关闭处理。
   - 非 Studio 环境下：客户端不创建任何 `gm_` UI 节点、不创建 GM `RemoteEvent`、`Bootstrap.send_gm` 返回 `false, "gm_disabled"`；服务端不注册 `snake_gm_dev` 通道、不监听 `Events.GM` 自定义事件、模拟拒绝所有 GM 指令。
2. **纯模拟内核零引擎依赖**
   - `common/` 与 `server/arena/` 不访问 `game` 或 `RunService`。
   - `Simulation.new({ gm_enabled = ... })` 将授权收敛为实例配置字段，默认 `false`；仅由服务端宿主把 `IsStudio()` 判定结果显式注入。
3. **`DevConfig` 职责收敛与单一源码部署**
   - `common/arena_rules/dev_config.lua` 移除 `GM_ENABLED`，仅保留 GM 专用传输通道名 `GM_CHANNEL = "snake_gm_dev"`。
   - 生产部署照常原样同步三端源码，不做物理剥离；移除 `tools/deploy.lua` 的 `--dev` 与 `tools/smoke.lua` 的 `--expect-mode` 参数。
4. **安全边界与验证分层职责**
   - **离线验证（L1 / L3）**：通过假宿主与真实适配测试强制覆盖 `IsStudio() == false`、服务缺失、调用抛错、返回值非布尔等关闭场景，以及双端隔离、主通道伪造拒收与通道清理契约。
   - **SE 实机验证（L4）**：不再区分 `dev`/`prod` 双构建，所有档位统一要求双端 `RunService:IsStudio() == true`；`quick` 正式档位保留并执行主通道 GM 边界探针（`gm_boundary`）：确认 `snake_gm_dev` 未进入协议通道表、经普通 `COMMAND` 主通道伪造 `gm_command` 被服务端静默丢弃（不产生 `GM_INJECT`、不改写 `score`），且后续正常转向输入仍能收敛并恢复朝向。

## 考虑过的备选

- **保留 `GM_ENABLED` 与 `deploy --dev` 双构建**：持续维护宿主文件覆写逻辑与双模式实机参数，存在开发态误同步到地图或回执口径分裂的风险，否决。
- **在部署阶段物理剥离 GM 模块与调用点**：引入源码预处理与构建变形，导致工作树与宿主文件不再逐字节一致，破坏 [ADR-0001](0001-repository-foundation.md) 的镜像部署校验与 [ADR-0007](0007-multi-dimensional-verification-and-device-fast-loop.md) 的内容闭包简单性，否决。

## 后果

- `lua tools/cli.lua deploy` 恢复为严格逐字节镜像同步，不再改写 `dev_config.lua`。
- `lua tools/cli.lua smoke`、`tools/device_lane.lua`、`tools/device_receipt.lua` 与 `tools/verification_device.py` 移除 `--expect-mode`，回执将模式固定记录为 `"studio"`，并校验报告中的 `mode.server_is_studio == true`、`mode.client_is_studio == true` 及 `quick` 档位的 `gm_boundary.ok == true`。
- 客户端试玩脚本（`client/test/ui/*_playtest.lua`）统一依赖文件顶部的 `RunService:IsStudio()` 守卫，不再分支读取 `DevConfig.GM_ENABLED`。
