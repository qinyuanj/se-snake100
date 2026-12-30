# 验证计划、本地档位与基准（#200）

本页沿用[目标分层 L0–L4](testing-pyramid.md)。`tools/verification.lua` 复用 `tools/ci_scope.lua` 的路径分类与静态依赖图，决定检查、依据和档位。钩子和按项执行只消费同一份计划，不另写分支表。CI 接线、深度作业及最终证据判定由 #202 负责。

## 从仓库根目录运行

需要 Git、Python 3.10+、仓库 Lua 5.4 工具链（含 LuaFileSystem、dkjson、luassert、Luacheck）。提交前还要有 `emmylua_check`；命中业务时按 [AgNesse 安装说明](agnesse-specs.md)准备 JDK 21、锁版 jar 与 Slim。验证不会自动安装。

```text
python tools/verify.py plan
python tools/verify.py edit
python tools/verify.py precommit --staged
python tools/verify.py precommit --no-cache --event push
```

- 默认取相对 `HEAD` 的暂存及未暂存差异，加未忽略的新文件。`--staged` 只取索引差异；存在未暂存改动或未跟踪文件时阻断，避免用工作树替暂存内容背书。部分暂存请先隔离其它改动。改名取删除和新增两端。
- `edit` 只跑 L0 静态契约与受影响 L1，不启动 JVM、编辑器或远程服务。`precommit` 加 EmmyLua；业务命中时执行 `python tools/agnesse/run.py run` 与 `lua tools/dst.lua fixed`。两者均**不传域筛选**，从各自清单扩域，核对执行量与正断言数。当前为 6 页和 10 条[固定种子](dst.md)，不计入 Lua 用例。
- `--no-cache` 只改变复用策略，不扩域。`push`、`schedule` 强制全量离线范围及冷跑；档位仍限制实际执行层级。默认总超时 120 秒，可用 `--timeout` 设正秒数。超时、非零退出、缺少证据、空断言均失败；3/15 秒是热路径性能目标，不是超时后放行的条件。
- `lua tools/cli.lua git-hook-init` 安装或升级仓库管理的钩子，不覆盖他人钩子。安装位置遵从 Git 的 `core.hooksPath`，普通 worktree 可能共享，实验请在独立克隆中执行。旧 `test quick` 不参与上述命令。

## #202 机械接口

用 Git 生成 UTF-8、NUL 结尾的路径流。直接使用 `--output` 避免 shell 改编码，先检查 Git 退出码。预建忽略目录 `evidence/`，把 `BASE` 换成实际基线。

```text
git diff --name-only --no-renames -z --output=evidence/changes.nul BASE...HEAD
python tools/verify.py plan --event pull_request --files-nul evidence/changes.nul
python tools/verify.py run --item static --event pull_request --files-nul evidence/changes.nul --check-plan evidence/plan.json --json
```

把第二条的标准输出原样保存为 UTF-8 `plan.json`。后续阶段用相同工具版本、同一检出和独立取得的原始改动集重算，不能信任计划自报的路径或成功记录。`--path` 可重复，适合本地复现，不用于证明 PR 范围。空列表扩大为全量；非法或截断路径、生成器异常、必跑组缺失、计划错配均非零退出，不可降级为空矩阵。

| JSON 字段 | 消费规则 |
|---|---|
| `plan.version`、`plan.paths`、`plan.domain`、`plan.route`、`plan.cold` | 版本 1；路径去重排序；`route` 保留旧分片信息，不能用它重新推导检查清单 |
| `plan.items[]` | 逐项读 `id`、`layer`、`required`、`reason`。仅 `required=false` 可按该理由跳过 |
| `plan.profiles` | `edit`、`precommit` 的有序组名；`emmy` 是 L0 的提交前子检查，不是独立 CI 作业 |
| `files`、`versions` | 静态、单测、集成、传输的具体文件；业务组有 `paths`、`uncertain`、`cases`；工具版本参与重算 |
| `run --json` | `plan_digest` 为整个计划文档按 Python `json.dumps(sort_keys=True)` 默认格式编码的 SHA-256；`item`、`planning`、`results[]`。结果含 `id`、`cached`、`seconds`、`count`（用例数、L2 断言数或 EmmyLua 通过标记），L2 另含 `cases` |

Stage 0 用 `run --item static`（含 EmmyLua）；Stage 1 分别用 `unit`、`agnesse`、`fixed`。不适用的项请求执行会失败。条件专项 `mutation`、`tla`，L3 `integration`、`dst`、`load`、`transport` 与 L4 `quick`、`core`、`matrix`、`pointer` 仅由计划声明，不在快速档执行。`integration`、`transport` 的文件集合取 `files` 对应键；另运行 `python -m unittest discover -s tests/verification` 及 `python -m unittest discover -s tests/agnesse` 检验工具。未准入模型不启动 TLC；实机回执按[实机说明](device-smoke.md)核验，不能以本地缓存冒充可信证据。

## 缓存边界

- L0/L1 仅用 `.toolcache/verify/executor`，直接执行 `fast_runner.lua` 或 EmmyLua，不读旧分片缓存，不在 Luacheck 内再次跳过。L2 仅用 `.toolcache/verify/receipt`。L3 和实机不用这些记录。
- 键含检查与命令参数、版本、解释器和工具、相关环境、输入路径和索引信息、文件内容。静态契约扫描整仓；单测按传递闭包；L2 包括清单、规格页或种子、夹具与业务闭包，AgNesse 另含桥接代码、jar、Slim、JDK。私有宿主的 `isolated_environment` 加载器按 LF 归一后校验摘要，只将已审定的 `env.require` 映射回普通依赖扫描。加载器变化须重新审查，未知加载不能复用。
- 每批前后核对文件清单、索引元数据及内容；缺失、冲突或漂移阻断。依赖不确定实跑且不发回执；执行失败撤销该批记录。冷跑不读或发布成功缓存。`lua tools/cli.lua test full --no-cache --compact` 也绕过旧分片缓存。

## 固定环境基准

```text
python tools/verify_bench.py edit --path server/gate/purchase.lua --samples 3 --output evidence/edit.json
python tools/verify_bench.py precommit --path server/gate/purchase.lua --samples 3 --output evidence/precommit.json
python tools/verify_bench.py dual --samples 2 --output evidence/dual.json
```

Windows 11 26220、Ryzen 5 5500（12 逻辑线程）、Python 3.12.10、Lua 5.4.6、Busted 2.3.0、luassert 1.8.0、dkjson 2.11、LuaFileSystem 1.9.0、Luacheck 1.2.0、EmmyLua 0.25.1、JDK 21.0.13.1、AgNesse `13961544`。同机隔离克隆，未独占 CPU。按外层进程墙钟计秒，近秩分位数，最慢项取全部样本的单项最大值；并发项不可相加。

| 场景与提交 | 路径 | n | P50 | P95 | 最慢项（秒） |
|---|---|---:|---:|---:|---|
| 编辑 `61fd1b6` | 冷 | 3 | 10.516 | 11.988 | `lint_test.lua` 10.063 |
| 编辑 `61fd1b6` | 热 | 3 | 1.130 | 1.969 | 计划与输入准备 1.016 |
| 提交前 `61fd1b6` | 冷 | 3 | 10.164 | 10.233 | `lint_test.lua` 9.312 |
| 提交前 `61fd1b6` | 热 | 3 | 0.984 | 1.095 | 计划与输入准备 0.781 |
| 全量双跑 `0588cf8` | 冷 | 2 | 265.328 | 290.049 | `busted` 208.386 |
| 全量双跑 `0588cf8` | 热 | 1 | 245.984 | 245.984 | `busted` 159.794 |

快速档固定购买域；冷跑禁用结果复用，热跑先预热一次再保持输入不变。两档热 P95 分别低于 3 秒和 15 秒，**不是每次编辑后都能命中**。静态守卫读全仓，输入变更后可能重付全仓 Luacheck 成本；已消除内层重复跳过、按闭包复用单测和规格，下一步可在执行器内按文件拆分 Luacheck，保留全仓语法与工程契约。热提交前复用 6 页 / 88 断言、10 条 / 70 断言。

双跑每次都串行执行 `full --no-cache` 与 `busted --run=full`，热指已跑过的环境，不允许靠跳过用例提速；没有清空 OS 页缓存。扩域前每边 923 个成功，冷样本为 290.049、265.328 秒，热样本另采一次。另有一次分片超过 120 秒，按失败处理，未放宽超时或计入成功样本。合入 #201 后在 `a30c214` 复核冷跑：95.159 + 163.195 秒（总计 258.353 秒），双方各 928 个成功，失败、错误、待定均为零。不同提交不混算分位数；小样本仅作基线，终态由 #203 重测。

## 实施记录

1. 先用组合路径、非法清单和删项负例固定计划边界，再复用 `ci_scope` 分类，避免 Markdown 规格或桥接探针误入文档档。
2. 复现冷跑写缓存、动态依赖误命中、索引单独漂移与空生成器误绿，分别用冷跑绕过、不可复用标记、前后快照和独立计划重算阻断。
3. 在独立 Git 仓库重复安装钩子、透传失败码并实跑冷热档；未暂存差异触发阻断。验证不依赖共享钩子或全局配置。
4. 合并 #201 后从两个全域清单取得输入与执行量，补齐私有宿主传递依赖，核验少跑时即使子进程退出零也不给回执。具体命令与原因可按 #200 分支提交历史追溯。
