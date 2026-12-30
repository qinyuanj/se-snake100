class Purchase:
    def __init__(self):
        self.scene = worker.request("new", "purchase")

    def call(self, operation, *args):
        return worker.request(operation, *args, scene=self.scene)

    def wait_for_revive(self):
        self.call("wait_for_revive")

    def buy(self, order_id, product):
        self.call("buy", order_id, product)

    def advance_time(self, seconds: float):
        self.call("advance_time", seconds)

    def receipt_at(self, index: int):
        return self.call("receipt_at", index)

    def suspend_next_write(self):
        self.call("suspend_next_write")

    def start_late_payment(self, product):
        self.call("start_late_payment", product)

    def pay(self, product):
        self.call("pay", product)

    def payment_panels(self):
        return self.call("payment_panels")

    def resume_late_payment(self):
        self.call("resume_late_payment")

    def receipt_count(self):
        return self.call("receipt_count")

    def saved_level(self, product):
        return self.call("saved_level", product)
