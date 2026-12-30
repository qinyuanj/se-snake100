{
  "type": "test",
  "tags": ["persistence", "callback-race"]
}
# CALLBACK-RACE：同刻断线与付款双序

同一个虚拟时刻，先到的付款可回执给原玩家，离线到账则不补发到下一会话。
两次通知均携带原玩家，重连后重放不再写入。

| script | fixtures.Transaction |
| --- | --- |
| buy; | A | SIZE |
| hold payment; | SIZE |
| release payment |
| disconnect |
| reconnect |
| release payment |
| check | read; | receipts | 1 |
| check | read; | receipt_id | A |
| check | read; | ok | true |
| check | read; | writes | 1 |
| check | read; | orders | A |
| check | read; | SIZE | 1 |

| script | fixtures.Transaction |
| --- | --- |
| buy; | A | SIZE |
| hold payment; | SIZE |
| disconnect |
| release payment |
| check | read; | receipts | 0 |
| reconnect |
| release payment |
| check | read; | receipts | 0 |
| check | read; | writes | 1 |
| check | read; | orders | A |
| check | read; | SIZE | 1 |
