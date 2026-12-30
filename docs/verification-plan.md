# 验证计划、本地档位与 CI（#200、#202）

本页沿用[目标分层 L0–L4](testing-pyramid.md)。`tools/verification.lua` 复用 `tools/ci_scope.lua` 的路径分类与静态依赖图，决定检查、依据和档位。钩子、按项执行和分阶段 CI 只消费同一份计划，不另写分支表。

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

## CI 四阶段和失败复现

[test.yml](../.github/workflows/test.yml) 的 PR 唯一必需检查仍是 **`gate`**。过渡期旧 `scope`、`static-and-native` 和 `unit` 矩阵仍独立运行，`gate` 先验原有六档结果元组，再验新证据；两边必须同时通过。旧链路不能替代新链路，#203 完成双运行器对账前不拆。禁止 `paths-ignore`、吞掉进程失败或把 `skipped` 当作成功。

| 阶段 | 工作流作业与证据 |
|---|---|
| 0 | `plan` 在 Windows 检出候选合并提交，以 PR 基线和头提交独立取三点差异（含改名前后路径）。重算计划、列明理由，冷跑三组静态契约及 EmmyLua；上传 `verify-plan`。 |
| 1 | `rules`（车道 `unit`，区别于旧矩阵）、`agnesse`、`fixed`、`special` 并行，各自重新取改动和计划，与 Stage 0 比对。交易守卫或夜间才执行 `mutate`，基线先绿，隔离副本中的每个破坏必须命中预期规格或 DST 断言。TLA+ 准入表为空，不安装、不启动 TLC，也不宣称已证明真实系统；新增模型须先说明有限状态、参与者、步数、公平性假设及未覆盖的真实行为，并补执行器和证据契约。 |
| 2 | `deep` 仅在 Stage 1 必跑作业成功且其余按计划跳过后运行。按计划跑 [支付交错探索](../specs/exploration/payment-race.json)、满房性能、相关整房集成及工具传输。性能文件只执行一次。传输包括 Python 工具套件、真实 CLI 子进程和 JVM/Slim/Lua 能力探针（含空套件、空断言、断桥）。 |
| 3 | `gate` 使用 `always()` 汇聚，在独立新作业检出 `trusted` 和 `candidate`。从前者加载工具链、Python、Lua 和全部核验依赖；后者只读数据。独立重算路径、计划、清单和跳过原因，核对所有上游状态、原始计划、提交、摘要、执行集合和正断言，再按[实机复核流程](device-smoke.md#独立复核与撤销)取 L4。任何缺失均失败。 |

`main` 推送和主线手动触发用 `push`，全量离线冷跑。定时入口同一工作流每天 18:23 UTC 在默认主线运行 `schedule`，独立 run、不取消或依赖 PR；预算从 64 扩到 1024，强制巡检变异。新车道一律不用成功缓存。工具链沿用校验过摘要的 Windows 发布包，Python `3.12.10`；需要 AgNesse 时使用 Temurin `21.0.13.1+2`（setup-java 精确版本写法 `21.0.13+1.2`），在每个 runner 的 `RUNNER_TEMP/se-agnesse` 安装锁版依赖，不依赖开发机目录。

每条车道用 `actions/upload-artifact` 在失败时也上传 `verify-<车道>`（静态用 `verify-plan`）。展开查看 `runner.log`、适用的 `failure.log`、探针日志和 `result.json`；成功结果含 `sha`、`lane`、`plan_digest`、`passed`，缺失不得补造。若探索找到反例，下载 `verify-deep/counterexample.json`，在同一提交执行 `lua tools/dst.lua replay <轨迹>` 和 `lua tools/dst.lua shrink <轨迹> <新文件>`，按 [DST 说明](dst.md)复核最小失败标识再评审入库，不自动改 PR。

本地复现：在根目录使用前述 `evidence/changes.nul`，按计划把 `static` 依次替换为必跑的 `unit`、`agnesse`、`fixed`、`special`、`deep`，每条车道使用独立输出目录。不要把本地结果当授权。

```powershell
python -m tools.verify_ci lane --lane static --event pull_request --files-nul evidence/changes.nul --sha (git rev-parse HEAD) --plan evidence/verify-plan/plan.json --output evidence/verify-plan
python -m unittest discover -s tests/verification
python -m unittest discover -s tests/agnesse
```

### 首次接线与核验器升级（仅管理员）

1. 首次 PR 的 `main` 还没有新计划器。Stage 0–2 在只读、无部署授权的候选作业运行，结果只是待验制品，不需引导变量。Stage 3 默认只认目标 `main` 的基线 SHA；缺少核验器就报错，**不从 PR 回退加载**。非主线手动触发不能充当 PR 判定。
2. 在仓库外的管理流程中，先限制 `.github/workflows/` 的改动及同名检查冒用（例如组织规则强制可信工作流，或受保护主线强制独立代码所有者审核并在新提交后撤销旧批准）。保留必需 `gate`、禁止绕过和直接提交。普通 PR 可修改自身工作流，仓内自检和检查名称本身不是安全边界。先保护 `ci-verifier`、`device-reviews` 的创建、更新、删除和强推，只允许独立管理员维护；不能让提交者自行批准或改策略。单有 API 的 `protected` 标志不足以证明权限分配正确。
3. 独立审计并在 `ci-verifier` 发布独立提交，包含审核过的 `test.yml`、工具链复合 Action、计划器、证据与回执核验器、规格目录和完整依赖。比对候选工作流和核验代码，尤其检查 `require` 链及改动范围；不能把分支直接指向 PR 头或合并 SHA。下列命令由管理员在可信环境执行，`N` 是**真实 PR 号**而不是 Issue 号，`SHA` 为核对过的 40 位小写提交号：

   ```text
   gh api repos/qinyuanj/se-snake100/branches/ci-verifier --jq '[.protected,.commit.sha]'
   gh variable set SE_TRUSTED_VERIFIER --repo qinyuanj/se-snake100 --body "N:SHA"
   gh run rerun RUN_ID --repo qinyuanj/se-snake100 --failed
   ```

4. 仅号匹配、受保护分支头与钉选 SHA 一致、工作流 Git 文件对象相同才使用该版本。引导只解决核验器来源，**不授予任何 L4 档位**。没有可信复核时应看到离线核验通过后 `gate` 阻断；不能跳过或手动改绿。合入后管理员用 `gh variable delete SE_TRUSTED_VERIFIER --repo qinyuanj/se-snake100` 取消临时钉选。再次改变工作流或不兼容的计划协议时重复独立复核。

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

### #202 接线记录

- 先用候选树替换脚本、计划删项、上游异常、少跑和跳过负例固定边界，再让受保护计划器只读候选输入，逐作业重算和对账。原有 `tools/verification_`、`tools/verify_` 已强制扩域，未新增重复路径表。
- 保留旧六档与 39 组矩阵契约；为首个主线无计划器的 PR 分离离线执行和独立核验。用实际工作流的 PowerShell 测错号、未保护、错 SHA、直接指向 PR、非主线手动运行；用离线 API 样本验证原始字节、错档、过期、非独立身份及并发撤销。
- Windows 隔离克隆先复现空 `PATH` 的 4 项部署失败，改用解析出的 Lua 绝对路径后 11 项通过。`5ced674` 相对 `08e0898` 的六条车道冷执行通过：L1 59 个文件 / 626 用例，AgNesse 6 页 / 88 断言，固定回归 10 条 / 70 断言，定向变异 10 项，探索 64 次 / 128 断言，整房等集成 127 项、性能 22 项、传输 13 个目标。夜间预算另测 1024 次 / 2048 断言。
- 在双检出上用上述真实制品运行末阶段脚本，隔离授权服务，确认离线核验通过后因 `core`、`pointer`、`quick` 缺可信来源退出 1。这是本地演练，不代表托管流水线、正式实机或 #203 全量双跑结果。
