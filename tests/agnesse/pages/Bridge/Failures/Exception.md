{
  "type": "test",
  "prune": true
}
# 意外 Lua 夹具异常不能通过

| script | fixtures.Probe |
| --- | --- |
| check | current | fresh |
| check | raise error | ok |
