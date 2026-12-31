# Testspec：战斗操控、榜单与安全等待态

## 模块与边界

`client.gate.api.Bootstrap` 自动挂载 `client.arena_panels`。几何和样式分别取自 `ui_layout.lua` 和 `ui_tokens.lua`。`client/test/ui/` 仅供 Studio 注入，不改动启动入口，不向生产模块添加测试接口。按钮本体是 `EUIImage`，文字是子 `EUITextLabel`（`<name>_text`）。检查显隐须考虑父链，检查字号须读标签，检查位置须区分根坐标和父节点内坐标。EUI 原点在左下。

### 运行前

1. 用 `EGGY_WORKSPACE` 指向真实绑定宿主，指定目标 `--editor-instance`。确认 SE 编辑空闲、地图 ID 与会话归属；逐文件比较三端源码、宿主和 `editor-cli --json code diff --workspace <宿主>`。仅本轮变更可按 `code push --dry-run --show-diff --json` 审阅后同步；复查无跳过、无意外删除、差异为空。其他人在用或出现外来改动立即停写。
2. `lua tools/cli.lua smoke --tier quick` 验证双端 `RunService:IsStudio() == true`、关键 UI 节点、快照推进与 `COMMAND` 主通道伪造 `gm_command` 拒收（非 Studio 零 GM 节点与关闭态由离线单测/假宿主覆盖）。`quick` 不自动停，运行者仅停止自己启动的会话并等编辑器空闲。
3. Studio 中运行 `lua tools/cli.lua smoke --tier matrix --viewports 4x3,1280x720,1200x540,960x540,800x480,450x800`。默认五场景，可用 `--scenes` 选择子集。每个场景独立重启，记录会话、设计根尺寸、相机与截图尺寸，不能把小窗截图尺寸当成 EUI 字体单位。若 `Free` 实际尺寸与请求不符，保留失败记录，在编辑器可用区域内选同比例尺寸另跑。结束恢复原画幅和本轮临时代码。

## 选色与入场（`color`）

- `color_modal_mask` 和 `color_modal_bg` 是同级节点。检查 `color_title`、`color_hint`、蛇体 `color_preview_*` 与上次配色高亮。12 个 `color_N_card`、卡内 `_swatch`、`_button` 均可单击；实测 `_button_text` 的长色名宽度。右上角从左到右为「永久强化」「榜单」，用左下摇杆转向、右下技能键施放。
- 从 `color_open_shop_button` 打开永久强化，隐藏色卡、阵亡摘要和倒计时，禁用摇杆。检查五项强化的效果与等级，点 `revive_shop_back_button` 回选色，比较前后 `UnitId` 集合。其他场景用第 3 张整卡进入战斗。

## 常驻信息与施放（`hud`）

- `hud_card_bg` 主读积分、节数，速度、体型、吸收并排。窄侧栏将积分与节数分行，徽章使用短名和整秒读数。`hud_status_bg` 仅在有增减益时出现；用 `Bootstrap.create_hud` 和手动快照覆盖六徽章两行满载，检查 `status_<id>_badge` 内名称、时间与边界，跨尺寸重排不得增删节点。以 `GetDescendants` 的 `UnitId` 差集隔离手动实例。
- 空手时 `skill_cast_button` 隐藏且关闭触控，原生 `JumpButton` 始终禁用。Studio 试玩下通过 GM 发放伪装地雷，检查 `skill_cast_disc`、挂在原生 `EUIClippingNode` 裁切层 `skill_cast_icon_clip` 下的圆形 `skill_cast_icon`，以及圆外 `skill_cast_badge` 下的 `skill_cast_caption`。四字名签不与热区相交，读取实际标签字体与字号，用 `TextService:GetTextSize` 不换行测宽；零测量不是通过。
- 点 `btn_open_shop` 展开右侧半屏商城。核对五项名称、效果、价格、等级与按钮，检查 `revive_modal_mask` 隐藏、原生摇杆和技能键可用。直接切换战斗榜再切回商城，点关闭回场，核对名签、技能热区及节点集合，最后展开商城截图。
- 视觉核对地面拾取物、头顶 `SceneGui` 下 `skill_scene_<序号>_icon` 和技能键的原色主图、角标颜色及轮廓。攻击红橙、陷阱紫、防御金、强化青绿。已布设地雷伪装成 `Food5`，不应带图标。十种技能逐一核对与单次抽样分开记录。

## 榜单（`leaderboard`）

- 按 Blade100 上线实机核对两处局部禁放区。左栏从返回到购物车，右栏从警报到表情，包含语音、聊天和图标间隙。即使 Studio 隐藏部分图标，仍检查 `btn_toggle_leaderboard` 的整块热区及展开后 `leaderboard_modal_bg` 的右缘。两者应贴近右栏内侧，竖屏的成长卡和榜单置于入口下方。检查成长卡在左上，永久强化与榜单入口在右上，战斗通知贴近上沿。用实际根节点尺寸核对中央 50% 宽、60% 高矩形，常驻信息、通知、展开榜单、名签、施放热区和左下摇杆均须避让。
- 战斗点 `btn_toggle_leaderboard`，`leaderboard_modal_bg` 展开而 `leaderboard_modal_mask` 不出现，原开关让位给 `leaderboard_close`。仅 `leaderboard_tab_kills`、`leaderboard_tab_revives` 可见。摇杆不关闭，Studio 试玩在开榜时分发施放点击，等权威持有清空。此处不等同物理点击。
- 用 `Bootstrap.create_leaderboard_panel` 注入两榜各十条合法消息。完整榜检查遮罩、前三领奖台、`leaderboard_platform_contribution` 未开放提示和 `leaderboard_platform_coins` 入口；平台回执不可用时不伪造数据。
- 切换战斗形态，检查十行顺序、行高与列值。`leaderboard_list` 裁切 `leaderboard_content`；装不下时 `ScrollToPercent` 并读取实际百分比，装得下时核对末行。比较切榜和滚动前后的固定 `leaderboard_self`，`_rank` 为“我的名次 17”，`_value` 取本人累计值。关闭手动实例，重开真实战斗榜截图，避免叠绘。

## 阵亡、复活和永久强化（`revive`）

- GM 发技能、快捷阵亡。检查 `revive_root`、全屏底板、`revive_countdown_card` 内死因与秒数、`revive_summary_card` 内阵亡前积分/节数/技能和共同规则。对照 `Bootstrap.view().local_player.revive`，不读取已消失的蛇体。`revive_mode_paradise_coin_card`、`revive_mode_keep_revive_card` 下的按钮、币种、效果和状态对应权威可用方式。无免费按钮。
- 点 `revive_open_shop_button`，等商城可见后检查摘要隐藏、`revive_shop_countdown_value` 与快照拍数同步下降、返回原页，再次打开，等待自动免费回场并恢复 HUD 和摇杆。按可见节点等下一帧投影，不以点击信号送达为页面已切换的依据。
- `revive_shop_card` 内 `revive_shop_<KEY>_*` 顺序为 `SNAKE_BODY`、`SIZE`、`SPEED`、`MAGNET`、`REVIVE_TIME_CARD`。检查 `_name`、`_status` 效果、`_level`、`_price_icon`、`_price` 和 `_button_text`。金豆 `15055`、乐园币 `15056`，方图原色、与金额居中。
- 只用独立 `Bootstrap.create_revive_panel` 手动实例的 `begin_revive`、`apply_revive_result`、`begin_purchase` 演练双卡互斥、拒绝恢复和五项“已满级 / 购买 / 不可用 / 待确认”组合。**不得点击任何付款按钮或调用付费请求端口**。最终截图的 `4.0s`、阵亡数据、待确认提示来自夹具，不是实付回执。

## 开发期 GM（`gm`）

`gm_toggle` 打开 `gm_drawer`，`gm_tab_attr/body/skill/immortal/quick` 对应 `gm_page_*` 互斥显示。测五个标签，检查无敌 10 秒、属性加档、发金钟罩和改分后的回执、蛇体和 HUD 联动。非 Studio 环境不得有 `gm_` 节点或开发通道（由离线单测/假宿主验证）。

## 证据与人工前台

- 每轮仅一个最终视觉检查点。检查 `evidence/playtest-<时间戳>/report.json`、`[TEST:GEOM]` 和 PNG，核对可读性、对齐、重叠、原生控件与视野、图标、留白和状态。要求日志零错误零告警，截图后 `Bootstrap.dispose()`，EUI 根除引擎画布外不得有残留，最后停止本轮。发布记录分别列明真实渲染、夹具、物理输入和未验项。保留证据待审阅，清理只能指定本轮 `--clean-evidence`。
- **仅人工前台**：确认目标实例和桌面焦点后，由验收人执行 `lua tools/cli.lua smoke --tier pointer --editor-instance <实例>`。工具通过 `SendInput` 点击选色、拖拽、开榜、正交拖拽、两次发放伪装地雷并分别点击与按空格，确认权威消耗后关榜。打开永久强化，再次拖拽转向、发放并点击施放伪装地雷，确认商城持续可见且权威持有清空。点击关闭后验证阵亡、免费复活和换点重拖。`skipped` 不算通过。
- 另由人工在按住 WASD 或摇杆时滚动、切榜、点技能热区边缘、同帧混按空格、按 `Escape`，复核左右手、下沉/取消、等待确认、成功扩散和拒绝恢复。确认全屏弹窗阻断操控。`OnClicked:Fire`、程序化滚动和离线输入替身均不能替代这一步。
