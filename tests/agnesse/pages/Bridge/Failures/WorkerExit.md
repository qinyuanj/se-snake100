{
  "type": "test",
  "prune": true
}
# 工作进程在最终断言后异常退出也不能通过

| script | fixtures.Probe |
| --- | --- |
| check | current | fresh |
| exit worker |
