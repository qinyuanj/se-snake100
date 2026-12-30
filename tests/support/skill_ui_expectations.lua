-- 独立于生产 SKILL_SPECS 的 10 技能名称与官方图标测试夹具，供真实引擎宿主与 HUD 单测共用。
local list = {
  { id = "InkBomb", label = "墨汁炸弹", image = "official://image/16577" },
  { id = "FireRing", label = "火环", image = "official://image/14008" },
  { id = "MudSwamp", label = "泥巴沼泽", image = "official://image/21675" },
  { id = "AutoTurret", label = "自动炮台", image = "official://image/15178" },
  { id = "Scalpel", label = "手术刀", image = "official://image/15803" },
  { id = "GoldenBell", label = "金钟罩", image = "official://image/14095" },
  { id = "Vacuum", label = "吸尘器", image = "official://image/14122" },
  { id = "SpeedBoots", label = "飞毛腿", image = "official://image/14050" },
  { id = "Giantize", label = "巨大化", image = "official://image/14202" },
  { id = "DisguiseMine", label = "伪装地雷", image = "official://image/14107" },
}
local by_id = {}
for _, entry in ipairs(list) do by_id[entry.id] = { entry.label, entry.image } end
return { list = list, by_id = by_id, hud_node_count = 33 + 5 + 6 - 1 + 3 + 1 }
