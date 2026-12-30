from concurrent.futures import Future
from itertools import count
import json
import os
import subprocess
from threading import Lock, Thread


class Worker:
    def __init__(self):
        self.process = subprocess.Popen(
            [os.environ.get("SE_AGNESSE_LUA", "lua"), "tools/agnesse/worker.lua"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            encoding="utf-8",
        )
        self.ids = count(1)
        self.pending = {}
        self.failure = None
        self.state_lock = Lock()
        self.write_lock = Lock()
        self.reader = Thread(target=self.read_responses, daemon=True)
        self.reader.start()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        try:
            self.request("shutdown")
            self.process.wait(timeout=5)
        except (RuntimeError, OSError, subprocess.TimeoutExpired) as error:
            self.abort()
            self.process.wait()
            raise RuntimeError(f"LUA_WORKER_EXIT ({self.process.returncode}): {error}") from error
        finally:
            self.reader.join()
            self.process.stdin.close()
            self.process.stdout.close()
        if self.process.returncode != 0:
            raise RuntimeError(f"LUA_WORKER_EXIT: {self.process.returncode}")

    def abort(self):
        if self.process.poll() is None:
            self.process.kill()

    def request(self, operation, *args, scene=None):
        reply = Future()
        with self.state_lock:
            if self.failure:
                raise self.failure
            request_id = next(self.ids)
            message = json.dumps({"id": request_id, "scene": scene, "op": operation, "args": args},
                                 ensure_ascii=True, allow_nan=False)
            self.pending[request_id] = reply
        try:
            with self.write_lock:
                self.process.stdin.write(message + "\n")
                self.process.stdin.flush()
            return reply.result(timeout=10)
        except TimeoutError as error:
            self.abort()
            raise RuntimeError(f"LUA_BRIDGE_TIMEOUT: {operation}") from error
        except OSError as error:
            raise RuntimeError(f"LUA_BRIDGE_WRITE: {operation}: {error}") from error

    def read_responses(self):
        try:
            for line in self.process.stdout:
                response = json.loads(line)
                with self.state_lock:
                    reply = self.pending[response["id"]]
                    if response["ok"]:
                        reply.set_result(response["value"])
                    else:
                        reply.set_exception(RuntimeError(response["error"]))
                    del self.pending[response["id"]]
            failure = RuntimeError("LUA_BRIDGE_EOF: Lua 工作进程输出已中断")
        except (ValueError, OSError, KeyError, TypeError) as error:
            failure = RuntimeError(f"LUA_BRIDGE_RESPONSE: {error}")
            self.abort()
        with self.state_lock:
            self.failure = failure
            for reply in self.pending.values():
                reply.set_exception(failure)
            self.pending.clear()
