# 实机快车道与验收回执（#198）

本工具只在真实 SE 编辑器运行探针。托管 CI 不启动、模拟或发布地图；只核验 [目标门禁](testing-pyramid.md) 要求的实机回执。正式档位和本地调优不互相替代。

## 本地使用

在当前任务工作树执行。共享编辑器、宿主工作区与地图只有一位写入者；先确认使用权、目标地图和编辑器实例。不要停止未知试玩、覆盖其他人的脚本或操作前台指针。下例从原仓读取绑定，不写原仓：

```powershell
$env:EGGY_WORKSPACE = (Get-Content ../se-snake100/.eggy-workspace -Raw -Encoding utf8).Trim()
$instance = '<目标编辑器 PID>'
$cli = "$HOME/.eggitor/cli/editor-cli.exe"
& $cli --editor-instance $instance --json status
& $cli --editor-instance $instance code diff --workspace $env:EGGY_WORKSPACE --json --show-diff
lua tools/cli.lua deploy

# 已对齐时：只读检查客户端挂载与拍推进、双端构建模式及当前会话日志
lua tools/cli.lua smoke --fast --expect-mode prod --editor-instance $instance

# 仅需部署时：先核实宿主与地图无未认领改动，再复核部署预览及交互推送预演
lua tools/cli.lua smoke --fast --apply --expect-mode prod --editor-instance $instance
```

- `--fast` 启用 `--no-restart`，只接受 `quick` 的定向调优探针；生产 GM 边界、转向与完整档位由正式验收负责。`--fast`、`--no-restart` 和允许告警的运行不会生成正式回执。
- 快车道对当前改动和待部署 Lua 先做语法及 Luacheck 检查。`--apply` 明确授权覆盖预览列出的宿主镜像文件，但不授权删除。只在编辑态、在线地图原先与宿主对齐时写入。审阅并输入 `push` 后才推送地图（持久化但不发布）；拒绝推送后宿主已更新，必须先复核其状态，不要盲目重试。
- 启动前和验收前核对仓库、宿主镜像的逐字节一致性及编辑器在线差异；启动前严格 `code validate`，只接受 `editor_verified=true`。只热用本工作树记录的同地图、同探针、同版本会话；部署后的新代码须先冷启生效。未知会话或环境不一致时停下，不自动接管。
- 共享环境的任何外部变化都可能令结果失败。工具核对已见会话与差异，但不能替代操作协调：SE CLI 没有向多个写入者提供跨操作事务。存在冲突时保留输出，请原作者协调，不要覆盖、清理或以旧日志补签。

## 正式档位

```powershell
lua tools/cli.lua smoke --tier quick --expect-mode prod --release-check --editor-instance $instance
lua tools/cli.lua smoke --tier core --expect-mode dev --editor-instance $instance
lua tools/cli.lua smoke --tier matrix --expect-mode prod --scenes color,hud,leaderboard --viewports 4x3,1280x720 --editor-instance $instance
```

`quick` 覆盖主链路，按需用 `--release-check` 复核真实商品目录；`core` 覆盖玩法和效果；`matrix` 逐画幅逐场景，不用一个会话重复填多轮。`pointer` 只由人工在独占前台时触发，随后由独立授权人复核；未执行、跳过或不能核对会话不得签收。不能以开发构建代替要求生产构建的计划。

通过的正式运行生成 `evidence/playtest-<时间戳>/report.json` 和同目录 `receipt.json`。报告保留真实会话、构建观测、日志窗口及适用的截图；回执记录来源类型、原始报告相对位置、精确报告字节摘要、会话及内容闭包。**它只是未授信的回执候选件**，不是可信 CI 来源。失败、跳过、旧会话和热调不生成回执。

## 内容与来源的独立核验

闭包从客户端、服务端和地图触发器的运行入口收集可静态确定的传递依赖，加入当前档位的探针及工具脚本、地图资产导出快照；按相对路径排序并使用 SHA-256。缺失或动态依赖直接拒绝。单独修改文档、无关单测或 `common/arena_rules/formulas.lua` 的纯公式正文不会冲掉已有回执；公式的加载依赖仍扫描，部署和热用版本仍核对公式字节。构建模式、地图、CLI/SDK、非矩阵实测画幅或矩阵计划、部署素材映射、探针和产物内容均影响适用证据。地图内未导出的场景、原始素材内容与发布平台环境需靠可信实机记录或独立复核确认，离线 verifier 不宣称能扫描地图包。

#202 在**可信入口**调用，不从 PR 的脚本或制品中接受自带授权，也不从待审报告反推必跑计划：

```lua
local verifier = require("tools.device_receipt")
local ok, reason = verifier.verify(candidate_root, smoke_args, environment, receipt_bytes, report_bytes, authority)
assert(ok, reason)
```

- verifier 本身及其 `require` 依赖从受保护的检出加载，`candidate_root` 是仅包含常规文件和目录的隔离候选检出，不接受符号链接或特殊文件。`smoke_args` 是验证计划规定的参数数组（显式 `--expect-mode`）；`environment` 由可信计划提供 `map_id`、`editor_cli`、`sdk_version`、非矩阵的 `viewport`（例如 `4:3/1185x889`）。
- `authority` **只能**由可信 runner 或受保护的独立复核记录构造：`kind = "run" | "review"`、不可由 PR 伪造的 `id`、经过平台确认的 `actor` 与 PR `submitter`、`receipt_sha256`（原始回执字节）、按运行顺序的 `sessions`。`pointer` 只接受 `review`。核验器拒绝同账号、错误摘要或错配会话，但不替可信入口访问授权服务。#202 要核对授权范围、运行/复核身份、记录归属与撤销状态；不可用时传 `nil` 并阻断。
- 报告与回执按原始字节读入，不能重新序列化。授权绑定回执，回执绑定报告；上传证据时一并保留适用截图和原日志。返回 `true` 或 `nil, reason`；无输入、空断言、不完整轮次、过期、错档、错环境或来源不明一律关闭。

## #198 实测与操作记录

2026-12-30，同一台 AMD Ryzen 5 5500 / Windows 11 Insider Preview，Lua 5.4.6、Luacheck 1.2.0、editor-cli 0.24.1（`0b3a03f`）/ SDK 10.0.404，同一 SE 草稿、`prod`、`4:3/1185x889`、定向 tick 探针。每轮先从已打开的编辑态冷启试玩，再在同会话热跑一次；每轮之间仅停止本次任务创建且再次核对过会话 ID 的试玩。冷启不包含编辑器进程启动。全程按入口进程墙钟计时（含前后版本校验和报告落盘，不含手工审阅、推送及组间停止）；P50/P95 用最近秩，不剔除慢样本。

| 样本 | n / 通过 | P50 | P95 | 最慢项 |
|---|---:|---:|---:|---|
| 冷启 | 5 / 5 | 25.495 秒 | 28.156 秒 | 第 5 轮：准备完成至探针结束 18.640 秒 |
| 热跑 | 5 / 5 | 13.674 秒 | 30.811 秒 | 第 1 轮：前置复核 10.344 秒，探针阶段 10.062 秒，后验与写入约 10.405 秒 |

热跑中位数在 20 秒内，尾延迟未达标；单次慢样本不能确认是编辑器、子进程启动还是主机争用导致。没有减少版本检查、放宽正式断言或把失败计为通过。下轮将 `status`、Lua 校验、在线 `diff` 和挂载轮询分项采样，先定位墙钟差异再优化。

| 轮 | 冷 / 热墙钟（秒） | 本地原始报告目录（相对 `evidence/`） |
|---|---:|---|
| 1 | 25.495 / 30.811 | `playtest-20261230-120256` / `playtest-20261230-120324` |
| 2 | 23.355 / 13.674 | `playtest-20261230-120404` / `playtest-20261230-120429` |
| 3 | 26.734 / 15.938 | `playtest-20261230-120450` / `playtest-20261230-120519` |
| 4 | 20.388 / 13.173 | `playtest-20261230-120541` / `playtest-20261230-120603` |
| 5 | 28.156 / 11.750 | `playtest-20261230-120622` / `playtest-20261230-120651` |

- 核对工作树：`task/194-198` 从 `integrate/spec-194` 的 `c2cd4f4` 分出；未写原仓、CI 工作流或其他任务的文件。
- 先红后绿：先暴露闭包漏变更、旧会话/授权假绿、部署闸门缺失、正式生产探针会干预热调，再按对应公开接缝补实现。保留全档位的旧用例门禁。
- 实机首查：多个编辑器实例，改为指定目标 PID。地图与宿主在线一致，但宿主的 `client/gate/bootstrap.lua` 与代码树不一致；初次版本闸门正确阻断（`playtest-20261230-115310`）。核对宿主文件等于历史 `46fdd18` 的 Git blob 且地图无其他差异后，人工审阅预演，只推送该路径；后验 99 个脚本一致。未发布地图。
- 初轮生产态原 `quick` 热跑未通过转向收敛（`playtest-20261230-115707`）。保留失败报告和正式转向断言，单列只读快车道后重新取上述十份样本。共享 #195 编辑器使用提示后只在状态、目标、宿主与地图均无冲突时执行，未再推送；未操作前台指针。
- 正式 `quick --expect-mode prod` 在在线、`editor_verified=true` 和新会话 `aa8b306` 的条件下退出 1（`playtest-20261230-120740`）：真实探针报告「转向收敛或恢复朝向失败」，未生成回执。没有其他可信来源，不能把热调或离线正例当作发布验收。复测时保持正式断言，先用日志/视图记录方向请求、实际观测与恢复，定位后再验收。
- 以上为本机调优实测，不是授权验收或 CI 凭据。补测时先独占绑定并重新核对导出，按计划补正式 `core`、选定 `matrix`，再由人员在前台执行并独立复核 `pointer`。如编辑器或平台不可用，保留失败证据并阻断对应验收项。
