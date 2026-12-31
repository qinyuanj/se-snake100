---
status: accepted
---

# 0004：客户端界面主调、多画幅布局真源与开发期 GM 边界

本 ADR 在完整保留 [ADR-0001](0001-repository-foundation.md) 的三端边界、`*/api.lua` 单一门面与部署安全契约、[ADR-0002](0002-snapshot-cadence-and-clipping.md) 的模拟节拍与热路径零新增分配基线，以及 [ADR-0003](0003-module-directory-layout.md) 的模块归属与授权边界的前提下，确立《百人贪吃蛇大战》客户端四个核心界面（常驻 HUD、进房选色、榜单、复活与复活商城）、开发期 GM 面板与多画幅适配的视觉主调、几何真源、引擎坐标换算约定与开发调试通道的权威边界。

## 视觉主调：战斗冷暗、弹窗明亮

- **战斗区常驻元素采用冷暗半透玻璃**：HUD 成长卡、动态徽章、技能圆键与名签统一采用冷暗底色。主动展开的轻量榜沿用明亮榜单底板，不加全屏遮罩。
- **弹窗区采用明亮浅白**：选色、榜单、复活与复活商城的模态底板统一使用 `31003`，其内部子卡统一使用 `11081`，弹窗按钮一律使用 `11081` 染色；不再混用 `10049`/`10047` 作为弹窗按钮，避免同一界面出现两套主调。
- **色块与头像使用纯色块**：12 色选色盘使用 `11018` 圆形块配 `11017` 色底，不使用带文字的九宫格底板。
- **遮罩统一使用 `14588`**，所有模态面板共用同一遮罩资产与同一档遮罩透明度。
- **字号只取受控字阶**：`ui_tokens.lua` 的 `FONT_SIZE` 是唯一真源（标题 40、次级标题 36、副标题 32、按钮/正文 28、说明 24），并以 4px 为最小栅格单位；面板内所有字号与间距必须由 `FONT_SIZE` 与 `GRID` 推导，禁止手写魔术值。复活界面在自身文本映射内整体上调一档受控字阶（倒计时与主标题 `TITLE=40`，商品名 / 价格 / 等级 / 付费复活卡标题与按钮 `SUBTITLE=32`，效果说明与底部反馈 `BODY=28`，辅助文案不低于 `CAPTION=24` 与缩放后 `MIN_FONT_SIZE`），不改动全局 `FONT_SIZE` 数值表或其他面板的字号映射。
- **资源 URI 必须在 `ASSET_META` 登记**：仅允许登记已在官方预设或 `docs/design/asset-plan.md` 核验过的 URI，`tests/unit/snake/ui_contract_guard_test.lua` 对全量面板节点做 URI 登记扫描。

## 多画幅布局：单一真源与六步空间分配

- **`client/arena_panels/ui_layout.lua` 是全部客户端几何的唯一真源**（Batch 3 已将原 `layout_util.lua` 并入 `ui_layout.lua` 经 `Layout.Util` / `api.LayoutUtil` 导出）：任何面板都不得自行推导游标、卡高或按钮间距。
- **分配顺序（#204）**：`Layout.compute_into` 依次计算设备安全区、平台原生禁区（含购物入口）、战场核心视野、左右手操作区、常驻信息、通知与弹窗。自动挂载时每个会话共用一个 `frame`，同尺寸直接复用；独立面板自持。消费者只读结果，不在面板或宿主补偏移。节点布局在 `Relayout` 中使用 `PanelBase.place_rect` 或 `PanelBase.place` 原地投影。
- **四类规则（#195）**：操作区中摇杆按短边相对 `1080` 缩放，技能施放键按 `frame.core_scale = min(1, 屏宽/1920, 屏高/1080)` 缩放，两者均保留 `120` 逻辑像素下限。阅读字阶按 `min(屏高/1080, 屏宽/1920)` 钳制在 `[0.55, 1.35]`，最小字号 16；4:3 不再用 `1728` 作横轴分母。成长卡主显积分和节数，辅显三项属性，最多两行动态增减益徽章，空闲不占位。决策面板按安全带调整列数、文案换行与行间距。场景保护带 `frame.scene_core` 至少覆盖横向 25% 到 75%、纵向 20% 到 80%。左上成长卡与徽章、右上设置与榜单入口、展开战斗榜、上沿短时通知、技能名签和操作热区均避让该矩形。空间不足先压缩内边距和间隔，再省略徽章图标、缩短状态名并显示整秒。窄榜分行显示名次与累计值，滚动列表与本人行独立。
- **系统禁放区（2026-12-31）**。依据 Blade100 上线实机和贪吃蛇标注图，CoreGui 只占用左侧返回至购物车、右侧警报至语音、聊天和表情两块局部竖栏，包含栏内空隙。按游戏有效宽度换算两块矩形，Studio「日志」无需额外占位。顶部中间和栏下空间可用。成长卡、设置和榜单入口尽量靠上、靠可用边缘。榜单按钮含热区和展开的战斗榜共用右栏内侧边界，竖屏将成长卡与战斗榜排在入口下方，利用中央保护区上方的空间。对照 TeamAI `eggy-se` 的 `6dzayh` 与 `xkt91s`。
- **模态安全区**。模态区使用 `modal_top` 与 `modal_avail_height` 分配高度。内容与系统栏高度相交时，左右水平安全边距对称取两侧避让距离及设备边距的最大值（`1920×1080` 下为 `168px`），栏下恢复设备边距。复活内容取消剩余高度的二次垂直居中，自 `modal_top` 按 4px 栅格顶对齐排布。
- **GM 抽屉锚点**：锚在左侧 HUD 统计卡右侧、与 HUD 同顶对齐；竖屏下钳制宽度并避让右侧榜单开关与左下原生摇杆、右下自绘技能按钮区（`client/arena_panels/ui_layout.lua` 保留 `frame.joystick` 与 `frame.skill_button` 作为 GM 抽屉避让区）。
- **两种榜单**：战斗榜是 HUD 右侧浮层，只有人屠榜与复活榜。`leaderboard_list` 裁切并滚动低位行，固定高亮的 `leaderboard_self` 是列表的兄弟节点，按接收方的 `self_entry` 展示，缺数据不推算名次。收起用关闭键或 `Escape`。选色入口才打开完整模态榜，含前三领奖台和独立平台入口。贡献榜无已核实 API 时如实显示未开放，投币榜按平台回执展示。
- **两个安全等待态共用独立商城**：选色保留 12 张整卡、上次配色与蛇体预览。阵亡页依次展示死因与倒计时、权威损失摘要和共同规则、两张付费卡与次级入口。打开永久强化时隐藏来源页；仅复活来源显示同步倒计时。返回恢复来源，回场直接关闭。五个强化槽独立，付费复活两卡互斥，不因切页重置待确认状态。详见[玩法第 5 节](../design/gameplay-spec.md#5-阵亡复活与永久商城)。
- **竖屏复活热区（#213）**：SE `450×800` 相机对应 `1920×3414` 逻辑根，按阅读字阶缩放的 72 高按钮实际仅约 17 像素。竖屏双卡主按钮与商城往返按钮用屏高相对 `1080` 的比例分配高度，不小于阅读缩放，先保留热区、再分配卡内留白。横屏和文本字阶不变。
- **复活效果文案**：实测竖屏强制换行时节点文本完整但截图仅显示“立即复活，”。能放下整句时保持单行，仅在可用宽度不足时分行；验收同时检查截图中的“重置”和“保留”，不能只看 `Text`。

## 引擎坐标换算约定

- **引擎原点为屏幕左下**，逻辑坐标一律使用左上角原点（x 向右、y 向下），换算只发生在宿主适配层 `client/gate/bootstrap.lua`：
  - 顶层节点：`Position.y = 屏高 - 逻辑 y - 节点高`；
  - 容器子节点：`Position.y = 父容器高 - 局部逻辑 y - 节点高`；
  - 节点在引擎中的绝对坐标 = 沿父链逐级累加 `Position`。
- **统一 `Anchor = (0, 0)`**：所有 UI 节点显式锚定左下角，避免引擎按默认中心锚点二次偏移。
- **父子容器是真容器**：面板的底板、卡片是真实的 `EUIImage` 父节点，子节点的坐标相对该父容器左下角原点换算；节点句柄在 `Init` 阶段一次性创建并缓存，运行期只做原地重排。
- **原地重排生命周期**：宿主读取 `EuiManager:GetDeviceResolution()`，面板在 `Relayout(sw, sh)` 中原地更新 `Position`/`Size`/`FontSize`，重排路径零 `CreateUnit`、零 `FindFirstChild` 查找、零声明式适配字段。
- **隐藏不等于销毁**：无技能或非 **HUD** 模式时右下技能施放按钮整按钮隐藏且 `TouchEnabled=false`（节点本身保留在树上，不在运行期增删节点）；HUD 与 GM 共用 `ui_tokens.lua` 的 `SKILL_SPECS`，名称仍经 `client/arena_panels/api.lua` 的 `skill_name` 导出。早期右上的独立头顶技能卡与原生 `JumpButton` 方案已由 2026-12-29 修订取代；早期自绘 `btn_cast_skill` 的“释放 / 技能名”与“无技能”文案槽也已废弃。

- **公开面板构造**：`Bootstrap.create_hud(parent)` 和 `Bootstrap.create_color_panel(parent)` 无需先调用 `Bootstrap.init()`。省略 `parent` 时使用本地 EUI 根。构造返回时初始几何已写入节点，显式 `Update`、`set_visible` 和 `Relayout` 在调用内完成投影。会话内创建的实例随会话释放，旧句柄不再写入节点。如果构造期间会话被释放，返回 `nil, "panel_disposed"`。
- **独立面板生命周期**：`UiKit` 的 HUD 和选色面板在 `new`、`Init` 后可直接同步重排和更新。独立面板自行驱动 Manual 树。`dispose()` 停止投影并释放自持树，外部挂接的树仍由调用方管理。`Bootstrap` 构造时重试一次失败的初始写入。如果重试仍失败，释放已创建的节点并返回 `nil, err`。

## 宿主 UI 原语实测约束（2026-12 SE 试玩取证）

以下结论来自 SE 编辑器实机（设备分辨率 1923×1080，截图缩放 0.6063），不是推测：

- **`EUIButton` 的内建文字在 `11081` 圆角矩形上不渲染**：`ButtonText`、`ButtonTextFont`、`ButtonTextFontSize` 全部写齐后仍得到空白按钮；换用 `10059`/`10049`/`10047`/`10060` 时 `ButtonText` 才正常居中显示，可见问题与按钮贴图自身相关。`EUIButton` 同时不渲染子节点。
- **因此按钮统一走「`EUIImage` 色块 + 子 `EUITextLabel`」**：色块用 `official://image/11017`（纯白块）染色承载 `TouchEnabled` + `OnClicked`（官方 `eui-fact-check.md` fact-2/fact-3 的推荐模式），文案挂在底板下的子 `EUITextLabel`（`<name>_text`，`Anchor=(0,0)`、`Size` 铺满底板、水平垂直居中、`TouchEnabled=false`），实测文字稳定落在按钮内且随重排跟随。
- **按钮禁用态表现为 `TouchEnabled=false` + 染色**：色块按钮没有 `EUIButton.Disabled` 字段，任何断言都必须读 `TouchEnabled` 与颜色，不得依赖 `Disabled`。
- **按下反馈用 `OnTouchBegan` / `OnTouchEnded` 切染色**：`EUIImage` 没有 `OnPressed`/`OnReleased`，只有 `EUISlider` 才有。
- **镜像例外（#212）**：2026-12-22 曾实测 `EUIJoystick` 设置可见与触控属性仍无法操作。默认保留左下原生摇杆；左手技能模式改用右侧 `right_joystick`，关闭原生摇杆，挂载失败回退默认手位。节点可见不代表已证实真机拖拽。手位、尺寸、偏移、信息密度及名签偏好由客户端端口读写，默认仅本次会话有效。
- **移动摇杆采用蛋仔原生摇杆（2026-12-27 实机修订，`editor-cli 0.23.4 / sdk 10.0.404`，试玩会话 `2c4d77d`）**：已移除此前的自定义 `EUIImage` 触摸盘摇杆（`joystick_move` / `joystick_move_knob`），改为启用蛋仔原生摇杆（`StarterGui:SetCoreGuiEnabled(Enums.CoreGuiType.Joystick, enabled)`）并订阅 `UserInputService.JoystickStart / JoystickMove / JoystickEnd`。
  - **事件实测语义**：`JoystickMove(x, y, length)` 派发屏幕空间单位向量 `(x, y)`（右为 `+x`、上为 `+y`）与像素偏移 `length`（按下首帧可能派发 `(0, 0, 0)`，须待越过死区后再激活）；`JoystickEnd` 在松手时触发，在 `SetCoreGuiEnabled(Joystick, false)` 关闭原生摇杆时同样触发。
  - **相机基底映射与快拨保护**：世界方向仍按当前相机 `CFrame.RightVector` 与 `CFrame.LookVector` 的水平投影换算（屏幕右 = `RightVector` 水平投影，屏幕上 = `LookVector` 水平投影）。2026-12-22 实机测得默认相机 `RightVector=(-1,0,0)`、`LookVector=(0,-0.819,-0.574)`，且 `WorldToViewportPoint` 证实 `+X` 落在屏幕左、`-Z` 落在屏幕上，因此默认/无相机回退为右拖映射世界 `-X`、上拖映射世界 `-Z`，不能硬编码右拖世界 `+X`。松手（`JoystickEnd`）发送 `(0,0)`；服务端对同一 tick 内先非零后零的方向指令，须保留本拍一次转向并在移动后清除方向输入，防止 33 ms 内快拨被同拍归零抵消（转向仍受 `360°/s` 上限约束）。
  - **输入门控**：战斗榜不离开 `HUD`，保留当前手位的摇杆、WASD、技能键和空格。`SelectColor`、`ReviveWaiting`（含独立商城）、非战斗完整 `Leaderboard`、`DevGM` 及 `dispose()` 阻断操控；其余六个原生动作/复位按钮（`JumpButton`、`RollButton`、`RushButton`、`LiftButton`、`BattleButton`、`ResetButton`）全模式禁用。
  - **PC 端 WASD 键盘方向操控**：通过 `UserInputService.InputBegan / InputEnded` 订阅 `Enums.KeyCode.W/A/S/D`（过滤非 `Keyboard` 类型与 `gameProcessedEvent=true` 的按下事件，松键事件始终清理状态），与原生摇杆共用同一套相机水平基底映射（`map_screen_direction`）与五模式门控；同一时刻摇杆优先于离散键盘，摇杆回中或松手后平滑接管仍按住的 WASD 方向；逐帧仅在有键处于按下态时按 `IsKeyDown` 纠偏防止窗口失焦卡键，切入 HUD 时同步一次当前按住的 WASD 键（稳态零分配）。
  - **服务端自动隐藏原生蛋仔角色**：`server/gate/host.lua` 对已存在的 `player.Character` 与 `player.CharacterAdded` 回调均执行 `Character.Visible = false`，实测可自动同步隐藏各端 `EggyUnit` 外观与阴影且不影响客户端原生摇杆输入，同时不访问在 SE 运行期会抛错的 `EnableController`。
  - **布局避让区保留**：`frame.joystick` 随手位换边，供成长卡、徽章、战斗榜与 GM 抽屉避让。
- **技能释放采用右下 EUI 自绘圆形技能图标按钮与 PC 空格键（2026-12-29 决策修订，局部修订 2026-12-28 原生 `JumpButton` 方案）**：2026-12-29 策划反馈（Issue #187）要求将当前 **SkillPickup / 技能道具** 图标直接放在右下施放位置并点击施放；SE 原生 `CoreGuiType.JumpButton` 不暴露换图、文案、位置或尺寸接口，且常驻右上独立「头顶技能卡」与原生按钮重复展示同一持有技能并挤占右上视野。因此重新采用 EUI 自绘路径，但仅保留一个不重复展示的右下技能图标按钮：
  - **修订依据**：2026-12-28 旧方案（启用 `JumpButton`、订阅 `ClickEggyJump`）满足技能释放触控但与策划“施放位置直接展示当前技能图标”诉求冲突；本修订将 `Enums.CoreGuiType.JumpButton` 纳入全模式永久禁用列表，不再启用原生动作按钮、不订阅 `ClickEggyJump`，也不采用原生键叠图方案。
  - **热区与圆外名签（#195）**：以 `1920×1080` 逻辑画布为基准，默认标准键中心距右 228、距底 204，`skill_cast_button` 透明热区 `264×264`，与原生跳跃键尺寸一致；大号 `296×296`。标准键 `skill_cast_disc` 直径 244、`skill_cast_icon` 原色方图边长 220。热点按 `frame.core_scale = min(1, 屏宽/1920, 屏高/1080)` 随画幅等比缩放，保底 `120×120` 可触控热区。默认在设备边距内预留双向偏移余量，换手时镜像到底角。受系统栏与中央区限制时先收紧偏移范围，再按侧栏可用宽度限制大号键。上方独立 `skill_cast_badge` 内的 `skill_cast_caption` 使用 `SUBTITLE=32`，四字名签不占按钮热区。纯图标只隐藏名签，不移动热区。
  - **圆形技能图标（原生裁切）**：`skill_cast_icon` 挂在 SE 原生 `EUIClippingNode` 节点 `skill_cast_icon_clip` 下，使用 `Tokens.ASSET.CIRCLE` 作圆形裁切图、`AlphaThreshold=0.05`、`Inverted=false`、`ClippingEnabled=true`；透明 `skill_cast_button` 热区保持矩形且不经裁切，原色方图在节点内按等比例缩放并由引擎裁成圆形，名签与角标继续挂在裁切层外。裁切层随按钮显隐、重排、弹入与下沉原位更新，不创建或销毁节点。
  - **反馈与门控**：空手隐藏，拾取弹入后就绪，按下下沉，提交后等待权威确认且不可重复点击，确认清空后扩散提示并隐藏，拒绝或超时恢复。全屏模式和释放时关闭触控。技能键按 `Tokens.SKILLS` 索引原地切换，运行期重排不创建或销毁节点。
  - **场景节点参数（#213）**：SE `CreateSceneNodeAtPosition` 的 `nodeInfo` 不能直接传入 `FVector2` 的 `Anchor`、`Size`，否则实机在读取长度时报错。先保留节点清理句柄，再用向量属性赋值；此限制不外推到 `World:CreateUnit`。
  - **三处图标（#205）**：地面技能道具、蛇头持有态和技能键共用原色主图与右下角标。角标用已登记的圆形和方块组合独立轮廓，攻击红橙、陷阱紫、防御金、强化青绿。按 ADR-0006 由宿主装配技能规格，不让面板和战场互相依赖。`SceneGui` 世界锚点按同屏峰值复用，取技能标识而非模型外观判定：未布设的伪装地雷显示陷阱角标，已布设的地雷和 `Food5` 均无图标。
  - **移除右上独立头顶技能卡**：移除 `hud_skill_bg`、`skill_caption`、`skill_slot_bg`、`skill_icon`、`skill_name` 及 `frame.hud_skill` / `SKILL_CARD_*` 避让残余，释放右上视野；蛇头上方 3D 技能模型供同场其他玩家观察博弈，渲染保持不变。
  - **复用权威施放链路与防重**：`skill_cast_button` 的 `OnClicked` 经宿主 `Bootstrap` 注入回调用与 PC 端 `Enums.KeyCode.Space`（`UserInputService.InputBegan`，过滤非 `Keyboard` 与 `gameProcessedEvent == true`）共用同一施放门面入口 `trigger_skill_cast`、单更新帧防重（同一 `advance` 帧内触控与空格最多提交一次 `cast_skill`）与 `150ms` 条件预缓冲；采用纯边沿触发，切入 `HUD` 时不自动补发持续按住的 `Space`；客户端不做本地乐观消费，待服务端快照清空 `held_skill` 后隐藏按钮。
  - **布局与避让**：`client/arena_panels/ui_layout.lua` 的 `frame.skill_button` 由“原生动作按钮预留禁区”改为右下自绘技能按钮几何真源，仍供 GM 抽屉避让与多画幅防重叠契约校验（与 `frame.joystick` 对称）；右上榜单开关保留带文字的自绘 `btn_toggle_leaderboard`，社交类原生按钮（`CommunicateButton` / `EmojiButton`）维持现状。
  - **实机自测口径**：`hud_playtest.lua` / `gm_playtest.lua` / `core_live_playtest.lua` 断言旧 `hud_skill_bg` 与 `btn_cast_skill` 节点缺失、`JumpButton` 全模式禁用、右下技能按钮随 `held_skill` 与界面模式显隐并原地切换 10 技能图标/名称；10 技能发放与释放闭环经真实 `skill_cast_button` `OnClicked` 触发（与 PC `Space` 共用宿主门面）；离线单测与集成测试覆盖 `OnTouchBegan/OnTouchEnded` 染色、同帧防重、150ms 预缓冲、五态门控与拒写重试。
  - **待集成阶段实机复验**：2026-12-29 修订后的多画幅 SE 实机物理点击与 PC 物理空格键验收由集成阶段统一串行执行；本节不提前声称新方案已获实机通过。
  - **2026-12-28 旧方案历史取证（已废止，仅作回归背景）**：旧方案曾核验 `Enums.KeyCode.Space = 32`、`Enums.UserInputType.Keyboard = 6`、`Enums.CoreGuiType.JumpButton = 2` 与 `UserInputService.ClickEggyJump` 信号存在，并曾记录 `JumpButton` 在选色/无技能/持技能/榜单/GM/释放/阵亡间的显隐切换；上述 `JumpButton` 显隐行为与右上 `hud_skill_bg` 技能卡均已被本次修订废止。`UserInputService` 输入事件仍按既有实测语义（`Keyboard=6`、`Space=32`）用于 PC 空格键施放。
- **RenderUnit 皮肤与四槽 `ModelColor` 实测约束（2026-12-22 对照实验修订）**：`ModelColor1~4` 是 4 个独立材质槽的颜色（`FColor3`），不是同一颜色的四个分量。`SetRenderMeshWithDefaultSkin(mesh)` 会同时设置 `SkinId` 与四槽默认颜色：例如 `59274_0` 默认槽 1 为 `(247,161,161)`（粉球来源），而食物模型四槽各不相同（`Food10` 奶油蛋糕靠四槽配色呈现草莓与奶油）。创建后**只写 `ModelColor1`** 会立即更新原生渲染，`ModelAlpha` 原地写入同样立即生效；但写入 `ModelColor2~4` 会触发原生皮肤默认色重载，把槽 1 重置回默认色，导致“读 `ModelColor1` 已是目标色、画面仍是粉球”。因此：
  - 统一通过 `SetRenderMeshWithDefaultSkin` 装载 mesh（`UseSkinList=false`），不走 `SetSlotModelColor`；需要自定义单色的对象（蛇头/蛇身、属性球、预警圈/泥坑/斩击/火环几何、护盾、被同色染色的炮台）只原地写 `ModelColor1`。
  - 需要保留官方自然多槽配色的食物与技能模型（`Food1/3/5/10`、墨汁炸弹、削笔刀、金钟、扫把、加速鞋、沙漏等）在装载默认皮肤后不改 `ModelColor1`；只有从自定义槽 1 染色切回自然外观时才把槽 1 恢复为 `MESH_SPECS[mesh].tint1`。
  - 换色与透明度变化原地更新，不销毁重建 `RenderUnit`，稳态帧零 `CreateUnit`、零 `Destroy`。
- **`RenderUnit` 尺寸归一与轴心对齐**：`Scale=(1,1,1)` 时 `RenderUnit.Size` 已是完整包围盒尺寸（例如 `59274` 为 `3×3×3 m`，`58178` 甜甜圈为 `10×3.5×10 m`），旧实现把逻辑目标直径直接当 `Scale` 导致蛇球放大 3 倍、甜甜圈放大 8 倍以上。宿主必须按 `MESH_SPECS[mesh].size` 归一：
  - 中心轴心模型（球、圆环、圆柱、立方体）`Position.Y = height_m`，`Scale` 按各轴目标尺寸除以基础尺寸。
  - 底部轴心模型（食物与道具模型）保持自然长宽比做最大边等比缩放，底部对齐逻辑底面 `height_m - diameter/2`（地面拾取物贴地、头顶技能悬于蛇头上方），不拉成球体高度也不浮空。
  - `SHAPES.disc` 使用平放圆柱 `90003`（原 `54670` 是 `10×10×0.01 m` 竖直平面），圆环 `59269` 位于水平 XZ 面；`54722` 实测尺寸为 `40×40×0.01 m` 异常扁平，不作属性道具模型。三种 `StatPickup` 按规格“蛇球等大 + 蓝/绿/独立光效”统一用 `59274` 球体染成蓝/绿/紫。
  - 缺失 mesh 时 `SetRenderMeshWithDefaultSkin` 在实机可能不抛错而写占位皮肤 `official://skin/0`；宿主须把抛错、返回失败与该占位皮肤一并视为装载失败并回退到 `fallback_mesh_id`，回退到基础几何时写入描述符颜色避免白模。
- **护盾球壳模型选择**：`54076`/`54077` 默认皮肤在 `ModelAlpha=0.2` 下实机几乎不可见；出生保护与金钟罩护盾统一使用 `59274` 球体、`ModelColor1` 染成蓝/金、`ModelAlpha=0.2`，球心对齐蛇头球心（`Position.Y = snake_diameter/2`），尺寸按护盾直径归一，实测可透出内部蛇头。
- **遮罩 `14588` 是半透渐变背景图**（不是纯色暗幕）：`Opacity=0.56` 时战场仍清晰可见，弹窗底板与战场之间靠 `31003` 明亮底板本身拉开层级，不额外叠暗色块。

## 开发期 GM 边界

- **运行期门控（由 [ADR-0008](0008-studio-only-gm-gating.md) 修订）**：已移除原 `GM_ENABLED` 编译期开关与 `deploy --dev` 注入；客户端与服务端宿主各自按 `RunService:IsStudio()` 独立判定（服务缺失、调用异常或非 `true` 一律关闭），纯模拟内核经 `Simulation.new({ gm_enabled = ... })` 默认关闭。`common/arena_rules/dev_config.lua` 仅保留 GM 通道名，源码照常原样同步部署，不做物理剥离。
- **开发通道不进协议通道表**：GM 使用独立通道名 `snake_gm_dev`，非 Studio 环境既不注册该 `RemoteEvent`，也不处理任何 GM 载荷；普通玩家在 `COMMAND` 主通道伪造 `gm_command` 消息必须被拒绝且不破坏后续正常指令流。
- **服务端不因开发通道放宽生产限频**：`Protocol.RATE_LIMITS[GM_COMMAND]` 的生产档位保持不变；开发专用闸口是独立实例、独立容量与独立补充速率，不修改共享常量。
- **GM 只改局内状态**：只写拾取计数、局内积分、头顶技能与金钟罩无敌，**绝不写入账号永久强化等级**；`clear_buffs` 不清除 **SpawnProtection**，**GoldenBell** 无敌与出生保护是两个彼此独立的状态。
- **GM 面板只有 5 个局内 Tab**（属性、蛇体、技能、无敌、快捷），不提供永久强化测试入口；面板仅在 Studio 环境创建，非 Studio 客户端零 GM 节点。

## 关闭与门控

- **服务端不注册开发桥接**：非 Studio 环境下不注册 `snake_gm_dev` 与 GM 自定义事件信号，既不产生 GM 事件，也不改变权威快照。
- **双端各自按引擎 `IsStudio()` 独立判定（fail-closed）**：详见 [ADR-0008](0008-studio-only-gm-gating.md)；非 Studio 关闭态由离线单测与假宿主测试验证，SE 实机验收核实双端 `RunService:IsStudio() == true` 与主通道伪造拒收。
- **验收门禁**：按根目录 AGENTS.md 执行双运行器全量与 EmmyLua。`tests/native/ui_contract_guard_test.lua` 守卫多画幅几何、资产与生命周期。SE 中按 `quick` 核实宿主与主通道 GM 边界，`matrix` 核对真实字宽、几何与截图，`pointer` 仅人工前台验收，不能把框架事件等同物理输入。

## 已否决的备选

- **全界面统一冷暗或全界面统一明亮**：战斗区需要与高饱和战场背景对抗，弹窗需要与战场背景拉开层级；单一主调要么让弹窗在明亮场景中糊掉，要么让 HUD 在深色场景中失去对比。
- **弹窗按钮混用 `10049`/`10047`**：两套按钮资产在同一界面并存会造成主调漂移，且两者的圆角与九宫格边距不一致，无法通过统一 Token 收敛。
- **把满榜硬塞进矮屏**：保留可读行高，低位名次滚动查看，不截断数据或压缩字号。
- **用声明式适配字段替代 `Relayout`**：面板节点的父链与尺寸在运行期会变，声明式适配无法保证多画幅下的绝对坐标与九宫格折叠正确。
- **在 `Relayout`/`Update` 热路径中创建、查找或销毁节点**：会破坏 UI 原地重排契约，导致节点泄漏与坐标漂移。
- **在 `RenderUnit` 上依次写 `ModelColor1~4` 四个槽位**：写槽 2~4 会触发原生默认皮肤重载并把槽 1 重置回默认粉色/白色；只写 `ModelColor1` 才会稳定染色。
- **用 ctor `SkinId` 而不走 `SetRenderMeshWithDefaultSkin` 或依赖 `54076`/`54077` 低透明皮肤**：前者会丢失多槽默认配色并把食物染成单色团块，后者在 `ModelAlpha=0.2` 下近乎不可见；统一走 `SetRenderMeshWithDefaultSkin` 加槽 1 染色与 `59274` 半透明球壳。
- **用 `EUIFrame` 作为面板容器**：`EUIFrame` 不提供背景，不能承载底板与遮罩的层级关系。
- **为 GM 通道放宽生产限频或复用生产限频常量**：前者会让开发开关泄漏到生产防护，后者在开发期会被正常玩家流量误伤；两者都改为独立配置。
- **把 GM 面板做成生产可见的调试入口**：生产构建必须零 GM 节点、零开发通道、伪造 `gm_command` 无效。
- **技能释放选用 `BattleButton` / `ResetButton` 或将 `RollButton` / `RushButton` / `LiftButton` 硬映射到榜单开关**：`BattleButton` 与 `ResetButton` 在 `UserInputService` 无公开点击信号（且 `ResetButton` 会触发隐藏原生蛋仔复位）；`Roll`/`Rush`/`Lift` 图标固定不可改，v1.00 规格无对应第二主动动作，强行映射到排行榜开关会造成严重语义错位。
- **用 `InputContext` / `InputAction` / `InputBinding` 替代自绘技能按钮**：`InputAction` 自身不渲染屏幕按钮，触屏端仍需绑定自绘 `EUIImage` 按钮，无法在施放位置直接展示当前技能图标。
- **继续使用原生 `JumpButton` 或在原生按钮旁叠自绘文字/图标提示**：原生按钮不暴露换图、文案、位置或尺寸接口，叠层方案在多画幅下易错位重叠，也无法满足“施放位置直接显示当前技能图标”的策划要求。
- **沿用早期 `btn_cast_skill` 的“释放 / 无技能”文案折叠槽**：占用按钮空间且与图标语义重复；新方案仅保留底环、1:1 原色技能图标与底部 `CAPTION` 技能名小标，无技能时整按钮隐藏。

## 后果

- 新增动态 UI 面板时，同步加入 `tests/native/repo_contracts_test.lua` 的 UI 原地重排扫描名单，并确认新文件的资源 URI 纳入扫描。
- 视觉方向在改动前须先出单文件 HTML 预览（`client/arena_panels/ui-design-mock.html`），`:root` 为唯一真源，并排候选且对近似渲染明确标注 ⚠️。
- 部署流程保持单一源码同步（见 [ADR-0008](0008-studio-only-gm-gating.md)）；非 Studio 关闭态（客户端零 GM 节点、服务端无开发通道与自定义事件、`IsStudio()` 异常按关闭处理）由离线单测与集成测试门禁守卫，SE 实机 `quick` 核验主通道伪造拒收与正常转向收敛。

## 编辑器卡死根因结论与剩余实机取证边界

- **早期怀疑已被证伪**：2026-12-21 曾根据「开 GM 抽屉截屏卡死、只开复活面板截屏未卡死」怀疑 GM 抽屉节点组合导致截屏重排不收敛。issue #44 后续取证否定了该归因：未开 GM、未截屏的纯选色入场路径同样复现 `ModMgr_ApplyCallback` 耗时雪崩，仅加适配层幂等缓存（pid `4092`）也未能阻止卡死。
- **已证实根因与修复**：玩家阵亡进入复活等待后本地蛇被移除，旧快照逻辑随之关闭 50 m 裁剪并下发全量快照，客户端 RenderUnit 持续增长直至编辑器主线程雪崩（详见 [ADR-0002](0002-snapshot-cadence-and-clipping.md) 与 PR #46）。修复改为复活等待期间按死亡坐标继续裁剪，实机连续运行 180 秒 `ModMgr` 最高 203 ms，`log trace` 为 `errors=0, warnings=0`，issue #44 已关闭。
- **适配层幂等缓存保留**：缓存虽然不是 #44 卡死的根因修复，但作为降低引擎属性穿透与 `Color.New` 调用的措施保留在 `client/gate/bootstrap.lua`（Batch 3 收敛至统一 `UiNode` 适配器的位置与 4 标量按钮色缓存）；属性值未变化时不得重复写引擎 setter 或构造 `Color`，值变化时必须写入，由 `tests/unit/snake/real_engine_adapter_test.lua` 的可证伪回归覆盖。
- **剩余实机取证边界**：#44 关闭不等于 #45 的实机验收全部完成。GM 抽屉展开态截图与点击联动、排行榜独立轮、复活等待与复活商城独立轮、多画幅实机几何取证仍由 issue #45 跟踪，未完成前不得宣称验收通过。
