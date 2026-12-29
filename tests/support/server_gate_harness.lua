-- 受支持的 owner 层测试支撑端口：向服务端门纯用例层（Clean Architecture Level 3）单测转发
-- Persistence、Purchase 与正式商品目录真源 GoodsCatalog（不是生产门面，生产门面为 server.gate.api）。
local Persistence = require("server.gate.persistence")
local Purchase = require("server.gate.purchase")
local GoodsCatalog = require("server.gate.goods_catalog")

return {
  Persistence = Persistence,
  Purchase = Purchase,
  GoodsCatalog = GoodsCatalog,
}
