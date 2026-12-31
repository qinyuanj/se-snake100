from bridge import Worker


worker: Worker | None = None


class LuaFixture:
    def __init__(self, name):
        self.scene = worker.request("new", name)

    def _call(self, operation, *args):
        return worker.request(operation, *args, scene=self.scene)


class Purchase(LuaFixture):
    def __init__(self):
        super().__init__("purchase")

    def wait_for_revive(self):
        self._call("wait_for_revive")

    def buy(self, order_id, product):
        self._call("buy", order_id, product)

    def buy_in_battle_shop(self, order_id, product):
        self._call("buy_in_battle_shop", order_id, product)

    def reopen_shop(self):
        self._call("reopen_shop")

    def shop_status(self, product):
        return self._call("shop_status", product)

    def advance_time(self, seconds: float):
        self._call("advance_time", seconds)

    def revive_times(self, count: int):
        self._call("revive_times", count)

    def waiting_seconds(self):
        return self._call("waiting_seconds")

    def revive_count(self):
        return self._call("revive_count")

    def receipt_at(self, index: int):
        return self._call("receipt_at", index)

    def suspend_next_write(self):
        self._call("suspend_next_write")

    def start_late_payment(self, product):
        self._call("start_late_payment", product)

    def pay(self, product):
        self._call("pay", product)

    def payment_panels(self):
        return self._call("payment_panels")

    def resume_late_payment(self):
        self._call("resume_late_payment")

    def receipt_count(self):
        return self._call("receipt_count")

    def saved_level(self, product):
        return self._call("saved_level", product)

    def saved_orders(self):
        return self._call("saved_orders")


class Transaction(LuaFixture):
    def __init__(self):
        super().__init__("transaction")

    def buy(self, request_id, product):
        self._call("buy", request_id, product)

    def store(self, outcome, count: int):
        self._call("store", outcome, count)

    def pay(self, product):
        self._call("pay", product)

    def disconnect(self):
        self._call("action", "disconnect")

    def hold_payment(self, product):
        self._call("hold_payment", product)

    def release_payment(self):
        self._call("release_payment")

    def reconnect(self):
        self._call("action", "reconnect")

    def retry_purchase(self):
        self._call("action", "retry_purchase")

    def fail_projection(self, attempts: int):
        self._call("fail_projection", attempts)

    def retry_board(self):
        self._call("action", "retry_board")

    def advance_ms(self, duration: int):
        self._call("advance_ms", duration)

    def mark_entity(self):
        self._call("action", "mark_entity")

    def kill(self):
        self._call("action", "kill")

    def read(self, field):
        return self._call("read", field)


class Probe(LuaFixture):
    def __init__(self):
        super().__init__("probe")

    def set_text(self, text):
        self.remember(text)

    def echo(self):
        return self.current()

    def remember(self, text):
        return self._call("remember", text)

    def current(self):
        return self._call("current")

    def worker_pid(self):
        return worker.process.pid

    def query(self):
        return self._call("query")

    def do_table(self, rows: list):
        return self._call("do_table", rows)

    def meet(self):
        return self._call("meet")

    def set_number(self, number: int):
        self._call("set_number", number)

    def below_bound(self):
        return self._call("below_bound")

    def open(self):
        return self._call("open")

    def block(self):
        return self._call("block")

    def ping(self):
        return self._call("ping")

    def release(self):
        return self._call("release")

    def raise_error(self):
        return self._call("raise_error")

    def exit_worker(self):
        return self._call("exit_worker")
