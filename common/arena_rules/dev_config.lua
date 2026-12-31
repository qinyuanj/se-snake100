-- 编辑器试玩期 GM 共享通道配置：运行期门控由客户端与服务端宿主各自按 RunService:IsStudio() 独立判定。
--
-- 门控语义（非 Studio 默认关闭）：
--   1. RunService:IsStudio() 非 true（含服务缺失或调用异常）时，客户端不创建 GM 节点与通道，服务端不注册 GM 通道/事件且模拟忽略 GM 指令。
--   2. 发布环境不存在 GM 传输通道，普通 COMMAND 通道上的 gm_command 一律拒收。
--   3. 纯模拟内核不依赖引擎全局，由服务端宿主把 IsStudio() 判定结果注入 Simulation.new({ gm_enabled = ... })。
local DevConfig = {}

-- 编辑器试玩期 GM 专用传输通道名；不进入协议通道表，非 Studio 环境不会创建该 RemoteEvent。
DevConfig.GM_CHANNEL = "snake_gm_dev"

return DevConfig
