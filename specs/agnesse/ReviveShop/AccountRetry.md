{
  "type": "test",
  "tags": ["persistence", "account-retry"]
}
# ACCOUNT-RETRY：写后超时不是未落账

变大订单 A 的前三次写入在落账前失败，最后一次落账后超时。重复付款不替代补写；
重连后第一次补写确认原单，第二次已无待决。`ACCOUNT-RETRY-ONCE` 核对最终等级。

| script | fixtures.Transaction |
| --- | --- |
| buy; | A | SIZE |
| store; | BEFORE | 3 |
| store; | UNKNOWN | 1 |
| pay; | SIZE |
| check | read; | write_history | BEFORE:0,BEFORE:0,BEFORE:0,UNKNOWN:1 |
| check | read; | receipts | 0 |
| check | read; | orders | A |
| pay; | SIZE |
| check | read; | writes | 4 |
| disconnect |
| reconnect |
| check | read; | online | true |
| retry purchase |
| check | read; | retry | true:completed |
| check | read; | receipt_id | A |
| check | read; | ok | true |
| retry purchase |
| check | read; | retry | false:no_pending_purchase |
| check | read; | panels | 1 |
| check | read; | receipts | 1 |
| check | read; | orders | A |
| check | read; | writes | 5 |
| check | read; | SIZE | 1 |
