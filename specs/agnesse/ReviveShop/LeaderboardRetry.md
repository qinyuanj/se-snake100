{
  "type": "test",
  "tags": ["persistence", "leaderboard-retry"]
}
# LEADERBOARD-RETRY：复活榜补写不重加档案增量

累计复活次数从六次起步。保级复活收到两次付款通知，档案首次写后超时，自定义存档四次绝对值写入均失败。
归档成功前本地档案保持原值；`LEADERBOARD-SOURCE-ONCE` 检查归档成功后的单次累计，离线强制补写后只落一次增量，重连再补不新增写入或版本。

| script | fixtures.Transaction |
| --- | --- |
| buy; | R | keep_revive |
| store; | UNKNOWN | 1 |
| fail projection; | 4 |
| pay; | keep_revive |
| pay; | keep_revive |
| advance ms; | 100 |
| advance ms; | 1100 |
| advance ms; | 2200 |
| advance ms; | 3300 |
| check | read; | lifetime | 6 |
| check | read; | deltas | 0 |
| check | read; | ranked | false |
| check | read; | projection_writes | 4 |
| disconnect |
| retry board |
| check | read; | board_retry | true |
| check | read; | write_history | UNKNOWN:0,OK:0 |
| check | read; | score | 7 |
| check | read; | lifetime | 7 |
| check | read; | delta_published | true |
| reconnect |
| retry board |
| check | read; | board_retry | true |
| check | read; | board_version | 1 |
| check | read; | deltas | 1 |
| check | read; | projection_writes | 5 |
| check | read; | score | 7 |
