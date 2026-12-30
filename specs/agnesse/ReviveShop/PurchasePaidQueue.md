{
  "type": "test",
  "tags": ["revive-shop", "purchase-paid-queue"]
}
# PURCHASE-PAID-QUEUE：迟到付款与跨窗口排队保护

玩家在复活等待态，两项永久强化均未升级。订单 A 先超时，迟到付款后的首次档案写入被挂起；
此时订单 B 付款。再经过一个支付超时窗口，玩家发起同商品订单 C。

| script | fixtures.Purchase |
| --- | --- |
| wait for revive |
| check | payment panels | 0 |
| check | saved level; | SIZE | 0 |
| check | saved level; | SPEED | 0 |
| buy; | A | SIZE |
| advance time; | 15.01 |
| check | receipt at; | 1 | A:false:purchase_timeout |
| suspend next write |
| start late payment; | SIZE |
| wait for revive |
| buy; | B | SPEED |
| pay; | SPEED |
| advance time; | 15.01 |
| check | receipt count | 1 |
| buy; | C | SPEED |
| check | receipt at; | 2 | C:false:conflict |
| resume late payment |
| check | receipt at; | 3 | A:true:1 |
| check | receipt at; | 4 | B:true:1 |
| check | payment panels | 2 |
| check | receipt count | 4 |
| check | saved orders | A,B |
| check | saved level; | SIZE | 1 |
| check | saved level; | SPEED | 1 |

第二条回执对应失败标识 `PURCHASE-PAID-QUEUE-C-CONFLICT`。
