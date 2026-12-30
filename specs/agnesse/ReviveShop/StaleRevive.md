{
  "type": "test",
  "tags": ["paid-revive", "stale-revive"]
}
# STALE-REVIVE：付款归属于发起时的会话和蛇体

免费复活后再次阵亡。先前的付费订单此时到账，即便玩家仍在复活等待，也只入复核账本。
`STALE-REVIVE-KEEP-REJECTED` 是保级订单的拒绝回执；同样验证乐园币复活。

| script | fixtures.Transaction |
| --- | --- |
| mark entity |
| buy; | OLD-K | keep_revive |
| advance ms; | 8100 |
| check | read; | same_entity | false |
| check | read; | waiting | false |
| kill |
| advance ms; | 200 |
| mark entity |
| pay; | keep_revive |
| pay; | keep_revive |
| check | read; | revive_result | OLD-K:keep_revive:false:invalid_state |
| check | read; | review | OLD-K:keep_revive:invalid_state |
| advance ms; | 200 |
| check | read; | same_entity | true |
| check | read; | waiting | true |
| check | read; | lifetime | 7 |
| check | read; | session_revives | 1 |
| check | read; | revive_receipts | 1 |

| script | fixtures.Transaction |
| --- | --- |
| mark entity |
| buy; | OLD-C | paradise_coin |
| advance ms; | 8100 |
| check | read; | same_entity | false |
| check | read; | waiting | false |
| kill |
| advance ms; | 200 |
| mark entity |
| pay; | paradise_coin |
| pay; | paradise_coin |
| check | read; | revive_result | OLD-C:paradise_coin:false:invalid_state |
| check | read; | review | OLD-C:paradise_coin:invalid_state |
| advance ms; | 200 |
| check | read; | same_entity | true |
| check | read; | waiting | true |
| check | read; | lifetime | 7 |
| check | read; | session_revives | 1 |
| check | read; | revive_receipts | 1 |

断线后原玩家的回调不能认领新玩家的同商品订单；新订单必须等自己的付款才复活。

| script | fixtures.Transaction |
| --- | --- |
| buy; | OLD | keep_revive |
| hold payment; | keep_revive |
| disconnect |
| reconnect |
| advance ms; | 200 |
| kill |
| advance ms; | 200 |
| mark entity |
| buy; | NEW | keep_revive |
| release payment |
| release payment |
| advance ms; | 200 |
| check | read; | review | OLD:keep_revive:invalid_state |
| check | read; | revive_result | OLD:keep_revive:false:invalid_state |
| check | read; | same_entity | true |
| check | read; | waiting | true |
| check | read; | session_revives | 0 |
| check | read; | lifetime | 6 |
| pay; | keep_revive |
| advance ms; | 200 |
| check | read; | revive_result | NEW:keep_revive:true |
| check | read; | same_entity | false |
| check | read; | session_revives | 1 |
| check | read; | revive_receipts | 2 |
