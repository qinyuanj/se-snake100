{
  "type": "test",
  "tags": ["paid-revive", "paid-revive-exclusive"]
}
# PAID-REVIVE：同次阵亡的两种付费复活互斥

同次复活等待只能打开一个付费复活面板。`PAID-REVIVE-SINGLE-PANEL` 观察开窗次数。
拒绝乐园币订单；保级订单重复付款只复活一次。下一次阵亡后允许选乐园币复活。

| script | fixtures.Transaction |
| --- | --- |
| mark entity |
| buy; | K | keep_revive |
| buy; | C | paradise_coin |
| check | read; | panels | 1 |
| check | read; | revive_result | C:paradise_coin:false:conflict |
| pay; | keep_revive |
| pay; | keep_revive |
| advance ms; | 200 |
| check | read; | revive_result | K:keep_revive:true |
| check | read; | revive_receipts | 2 |
| check | read; | same_entity | false |
| check | read; | waiting | false |
| check | read; | session_revives | 1 |
| kill |
| advance ms; | 400 |
| buy; | NEXT | paradise_coin |
| pay; | paradise_coin |
| advance ms; | 200 |
| check | read; | revive_result | NEXT:paradise_coin:true |
| check | read; | panels | 2 |
| check | read; | session_revives | 2 |
