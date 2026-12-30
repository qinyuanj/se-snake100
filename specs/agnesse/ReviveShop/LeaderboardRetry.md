{
  "type": "test",
  "tags": ["persistence", "leaderboard-retry"]
}
# LEADERBOARD-RETRY：复活榜补写不重加档案增量

累计复活次数从六次起步。保级复活收到两次付款通知，档案首次写后超时，复活榜四次投影均失败。
`LEADERBOARD-SOURCE-ONCE` 检查首轮写入；离线补写后复用原增量，重连再补不新增版本。

| script | fixtures.Transaction |
| --- | --- |
| buy; | R | keep_revive |
| store; | UNKNOWN | 1 |
| fail projection; | 4 |
| pay; | keep_revive |
| pay; | keep_revive |
| advance ms; | 200 |
| check | read; | write_history | UNKNOWN:0,OK:0 |
| check | read; | lifetime | 7 |
| check | read; | deltas | 1 |
| check | read; | ranked | false |
| check | read; | projection_writes | 4 |
| disconnect |
| retry board |
| check | read; | board_retry | true |
| check | read; | score | 7 |
| check | read; | delta_published | true |
| reconnect |
| retry board |
| check | read; | board_retry | true |
| check | read; | board_version | 1 |
| check | read; | deltas | 1 |
| check | read; | projection_writes | 5 |
| check | read; | score | 7 |
