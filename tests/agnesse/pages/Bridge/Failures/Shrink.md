{
  "type": "test",
  "prune": true
}
# 失败必须保留断言，缩到最小反例而不是原始抽样

| property:fixtures.Probe |
| --- |
| trials | 30 |
| seed | 4 |
| number | below bound? |
| int:0..200 | true |

| sequence:fixtures.Probe |
| --- |
| trials | 8 |
| steps | 4..4 |
| seed | 1 |
| state | phase=new |
| command | when | next | result? |
| open | phase=new | phase=open | ok |
| block | phase=open | phase=blocked | ok |
| ping | phase=blocked | | ok |
| release | phase=blocked | | refused |
