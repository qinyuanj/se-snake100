{
  "type": "test"
}
# 同一管道上的两条 Slim lane 必须重叠

每条调用只有在另一条实际到达 Lua 时才返回。只提交一路或持锁等回复都会失败。

| sequence:fixtures.Probe |
| --- |
| trials | 4 |
| seed | 1 |
| threads | 2..2 |
| steps | 1..1 |
| command | when | next | result? |
| meet | | | both arrived |
