{
  "type": "test",
  "prune": true
}
# Slim 启动中断不能通过

```agnesse
define COMMAND_PATTERN
"${SE_AGNESSE_PYTHON}" -c "raise SystemExit(23)"
```

| script | fixtures.Probe |
| --- | --- |
| check | current | fresh |
