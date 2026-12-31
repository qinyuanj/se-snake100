{
  "type": "test",
  "tags": ["revive-shop", "battle-shop"]
}
# 战斗中购买减时卡

六次复活后再阵亡，总等待 20 秒。战斗中下单，阵亡后等了 3 秒才付款。

| script | fixtures.Purchase |
| --- | --- |
| revive times; | 6 |
| check | revive count | 6 |
| buy in battle shop; | A | REVIVE_TIME_CARD |
| check | payment panels | 7 |
| wait for revive |
| reopen shop |
| check | shop status; | REVIVE_TIME_CARD | 待确认 |
| advance time; | 3 |
| check | waiting seconds | 17 |
| pay; | REVIVE_TIME_CARD |
| advance time; | 0.2 |
| check | receipt at; | 1 | A:true:1 |
| check | waiting seconds | 12 |
| check | saved level; | REVIVE_TIME_CARD | 1 |
| advance time; | 12 |
| check | revive count | 7 |

初次等待 8 秒，第二张卡将总等待压到 1 秒。

| script | fixtures.Purchase |
| --- | --- |
| advance time; | 0.2 |
| buy; | A | REVIVE_TIME_CARD |
| pay; | REVIVE_TIME_CARD |
| buy; | B | REVIVE_TIME_CARD |
| wait for revive |
| pay; | REVIVE_TIME_CARD |
| advance time; | 0.2 |
| check | waiting seconds | 1 |
| advance time; | 1 |
| check | revive count | 1 |

已等满 3 秒时首张卡到账，余时归零，重复通知也只触发一次免费复活。

| script | fixtures.Purchase |
| --- | --- |
| advance time; | 0.2 |
| buy; | C | REVIVE_TIME_CARD |
| wait for revive |
| advance time; | 3 |
| pay; | REVIVE_TIME_CARD |
| pay; | REVIVE_TIME_CARD |
| advance time; | 0.2 |
| check | revive count | 1 |
| check | saved level; | REVIVE_TIME_CARD | 1 |

战斗订单跨过付费复活后到账，保留新一轮的等待。连续复活后，减时仍在 60 秒封顶区间。

| script | fixtures.Purchase |
| --- | --- |
| advance time; | 0.2 |
| buy; | A | REVIVE_TIME_CARD |
| revive times; | 1 |
| wait for revive |
| pay; | REVIVE_TIME_CARD |
| advance time; | 0.2 |
| check | waiting seconds | 10 |
| check | saved level; | REVIVE_TIME_CARD | 1 |
| buy; | B | REVIVE_TIME_CARD |
| pay; | REVIVE_TIME_CARD |
| advance time; | 0.2 |
| check | waiting seconds | 5 |
| revive times; | 33 |
| check | revive count | 34 |
| buy; | C | REVIVE_TIME_CARD |
| wait for revive |
| pay; | REVIVE_TIME_CARD |
| advance time; | 0.2 |
| check | waiting seconds | 60 |
| check | saved level; | REVIVE_TIME_CARD | 3 |
