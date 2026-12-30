{
  "type": "test"
}
# 表型、符号、异常和场景隔离

| decision:fixtures.Probe |
| --- |
| text | echo? |
| 复活:蛇，引号" | 复活:蛇，引号" |

| query:fixtures.Probe |
| --- |
| name | rank |
| 蛇 | 7 |

| table:fixtures.Probe |
| --- |
| shape | 2 |

| script | fixtures.Probe |
| --- | --- |
| $pid= | worker pid |
| $saved= | remember | 付款A |
| check | remember | $saved | 付款A |
| check | current | 付款A |
| check | raise error | EXCEPTION:=~/LUA_FIXTURE_ERROR.*PROBE_INTENTIONAL_ERROR/ |

| script | fixtures.Probe |
| --- | --- |
| check | worker pid | $pid |
| check | current | fresh |
