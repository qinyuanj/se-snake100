-- 复活等待与 ReviveShop 展示文案与目录定义；文案与数值分别来自 gameplay-spec.md 与 Config。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Tokens = require("client.arena_panels.ui_tokens")

local Config = Kernel.Config
local REVIVE = Config.REVIVE
local UPGRADES = Config.PERMANENT_UPGRADES
---@type table<string, string>
local REVIVE_MODES = Protocol.REVIVE_MODES
---@type table<string, string>
local UPGRADE_IDS = Protocol.UPGRADES
local REASONS = Protocol.REJECTION_REASONS

---@class ClientReviveModeDef
---@field id string
---@field label string
---@field price_icon string
---@field price_text string
---@field effect_text string
---@field wrapped_effect string

---@class ClientReviveShopDef
---@field id string
---@field label string
---@field effect_text string
---@field battle_effect string
---@field price_icon string
---@field default_price integer
---@field default_max_level integer

local ReviveConfig = {}

-- 三种复活方式的效果说明分别展示在各自区域（对齐 docs/design/gameplay-spec.md 第 5.4 节）。
ReviveConfig.COUNTDOWN_EFFECT_TEXT = "免费复活：重置本局成长与持有技能"
ReviveConfig.SHARED_RULES = "所有复活均保留永久强化，清除临时 Buff"
ReviveConfig.AUTO_HINT = "倒计时结束后自动免费复活"

ReviveConfig.STATUS_EMPTY = ""
ReviveConfig.STATUS_PENDING = "待确认"
ReviveConfig.STATUS_UNAVAILABLE = "不可用"
ReviveConfig.STATUS_BUY = "购买"
ReviveConfig.STATUS_MAX_LEVEL = "已满级"
ReviveConfig.STATUS_PURCHASE_OK = "购买成功"
ReviveConfig.STATUS_PURCHASE_FAILED = "购买失败"
ReviveConfig.STATUS_REVIVE_OK = "复活成功"
ReviveConfig.STATUS_REVIVE_FAILED = "复活失败"
ReviveConfig.COUNTDOWN_CAPTION = "免费复活倒计时"
ReviveConfig.SHOP_TITLE = "永久强化"
ReviveConfig.SHOP_COUNTDOWN = ReviveConfig.COUNTDOWN_CAPTION
ReviveConfig.SHOP_BACK = "返回"
ReviveConfig.BATTLE_HINT = "成长下次出生生效，减时卡缩短等待"
ReviveConfig.PORTRAIT_HINT = "成长下次出生生效\n减时卡缩短复活等待"
ReviveConfig.PENDING_HINT_TEXT = "已拉起支付面板，未付款稍候自动恢复，不影响购买其他商品"

-- 免费复活倒计时结束自动触发，不再作为界面选项卡片展示。
local coin_effect = "立即复活，\n重置本局成长与持有技能"
local keep_effect = "立即复活，\n保留本局成长与持有技能"
---@type ClientReviveModeDef[]
ReviveConfig.MODE_ROWS = {
  {
    id = REVIVE_MODES.PARADISE_COIN,
    label = "乐园币复活",
    price_icon = Tokens.ASSET.ICON_PARADISE_COIN,
    price_text = string.format("%d", REVIVE.PARADISE_COIN_REVIVE_PRICE),
    wrapped_effect = coin_effect, effect_text = coin_effect:gsub("\n", ""),
  },
  {
    id = REVIVE_MODES.KEEP_REVIVE,
    label = "保级复活",
    price_icon = Tokens.ASSET.ICON_GOLD_BEAN,
    price_text = string.format("%d", REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS),
    wrapped_effect = keep_effect, effect_text = keep_effect:gsub("\n", ""),
  },
}

local function text_length(text)
  local _, chars = text:gsub("[^\128-\191]", "")
  return chars
end

ReviveConfig.MODE_EFFECT_CHARS = 0
for _, mode in ipairs(ReviveConfig.MODE_ROWS) do
  ReviveConfig.MODE_EFFECT_CHARS = math.max(ReviveConfig.MODE_EFFECT_CHARS, text_length(mode.effect_text))
end

---@type ClientReviveShopDef[]
ReviveConfig.SHOP_ROWS = {
  {
    id = UPGRADE_IDS.SNAKE_BODY,
    label = "永久蛇身",
    effect_text = "出生蛇身", battle_effect = "+1 节",
    price_icon = Tokens.ASSET.ICON_GOLD_BEAN,
    default_price = UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS,
    default_max_level = UPGRADES.SNAKE_BODY.MAX_LEVELS,
  },
  {
    id = UPGRADE_IDS.SIZE,
    label = "永久变大",
    effect_text = "体型间距", battle_effect = "+10%",
    price_icon = Tokens.ASSET.ICON_GOLD_BEAN,
    default_price = UPGRADES.SIZE.PRICE_GOLD_BEANS,
    default_max_level = UPGRADES.SIZE.MAX_LEVELS,
  },
  {
    id = UPGRADE_IDS.SPEED,
    label = "永久加速",
    effect_text = "出生速度", battle_effect = "+10%",
    price_icon = Tokens.ASSET.ICON_GOLD_BEAN,
    default_price = UPGRADES.SPEED.PRICE_GOLD_BEANS,
    default_max_level = UPGRADES.SPEED.MAX_LEVELS,
  },
  {
    id = UPGRADE_IDS.MAGNET,
    label = "永久吸力",
    effect_text = "吸收半径", battle_effect = "+0.5m",
    price_icon = Tokens.ASSET.ICON_GOLD_BEAN,
    default_price = UPGRADES.MAGNET.PRICE_GOLD_BEANS,
    default_max_level = UPGRADES.MAGNET.MAX_LEVELS,
  },
  {
    id = UPGRADE_IDS.REVIVE_TIME_CARD,
    label = "减时卡",
    effect_text = "复活等待", battle_effect = "-5s",
    price_icon = Tokens.ASSET.ICON_GOLD_BEAN,
    default_price = UPGRADES.REVIVE_TIME_CARD.PRICE_GOLD_BEANS,
    default_max_level = UPGRADES.REVIVE_TIME_CARD.MAX_LEVELS,
  },
}

-- 等级文案 “当前/上限” 的最宽字符数，供布局在最窄画幅保证零截断。
ReviveConfig.SHOP_LEVEL_CHARS = 0
ReviveConfig.SHOP_NAME_CHARS, ReviveConfig.SHOP_EFFECT_CHARS = 0, 0
for _, row in ipairs(ReviveConfig.SHOP_ROWS) do
  row.effect_text = row.effect_text .. " " .. row.battle_effect
  local chars = #tostring(row.default_max_level) * 2 + 1
  if chars > ReviveConfig.SHOP_LEVEL_CHARS then ReviveConfig.SHOP_LEVEL_CHARS = chars end
  ReviveConfig.SHOP_NAME_CHARS = math.max(ReviveConfig.SHOP_NAME_CHARS, text_length(row.label))
  ReviveConfig.SHOP_EFFECT_CHARS = math.max(ReviveConfig.SHOP_EFFECT_CHARS, text_length(row.effect_text))
end

local REASON_LABELS = {
  [REASONS.INVALID_STATE] = "当前状态不可操作",
  [REASONS.INSUFFICIENT_FUNDS] = "余额不足",
  [REASONS.MAX_LEVEL] = "已满级",
  [REASONS.NOT_FOUND] = "商品不存在",
  [REASONS.NOT_FOR_SALE] = "商品未在售",
  [REASONS.DUPLICATE] = "请勿重复提交",
  [REASONS.RATE_LIMITED] = "操作过快",
  [REASONS.CONFLICT] = "请求冲突",
  [REASONS.INVALID_PAYLOAD] = "请求参数无效",
  [REASONS.STALE_SEQUENCE] = "请求已过期",
  [REASONS.EXPIRED] = "请求已超时",
  [REASONS.PURCHASE_TIMEOUT] = "付款已超时",
}

ReviveConfig.PURCHASE_FAIL_TEXT = {}
ReviveConfig.REVIVE_FAIL_TEXT = {}
for reason, label in pairs(REASON_LABELS) do
  ReviveConfig.PURCHASE_FAIL_TEXT[reason] = ReviveConfig.STATUS_PURCHASE_FAILED .. ": " .. label
  ReviveConfig.REVIVE_FAIL_TEXT[reason] = ReviveConfig.STATUS_REVIVE_FAILED .. ": " .. label
end

-- 全部 9 种协议死因的静态中文归因文案（模块加载期预分配，Update 热路径零拼接）。
local DC = Protocol.DEATH_CAUSES
ReviveConfig.DEATH_CAUSE_TEXT = {
  [DC.WALL] = "阵亡原因：撞到战场边界",
  [DC.SNAKE_BODY] = "阵亡原因：撞上敌方蛇身",
  [DC.HEAD_ON_HEAD] = "阵亡原因：与对手迎面对撞",
  [DC.SCORE_DEPLETED] = "阵亡原因：积分耗尽阵亡",
  [DC.INK_BOMB] = "阵亡原因：被墨汁炸弹炸飞",
  [DC.FIRE_RING] = "阵亡原因：被火环灼烧淘汰",
  [DC.AUTO_TURRET] = "阵亡原因：被自动炮台击毁",
  [DC.SCALPEL] = "阵亡原因：被手术刀斩杀",
  [DC.DISGUISE_MINE] = "阵亡原因：误踩伪装地雷引爆",
}

return ReviveConfig
