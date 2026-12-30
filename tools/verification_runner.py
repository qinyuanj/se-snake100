from dataclasses import dataclass
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import tempfile
import time


@dataclass(frozen=True)
class Check:
    id: str
    layer: str
    command: tuple[str, ...]
    inputs: tuple[Path, ...]
    uncertain: bool = False
    cases: int = 1

    def owner(self):
        if self.id in ("fixed", "agnesse"):
            if self.layer == "L2":
                return "receipt"
        elif self.layer in ("L0", "L1"):
            return "executor"
        raise ValueError(f"检查与缓存职责不符：{self.layer}/{self.id}")


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def fingerprint(check, versions, hashes, index):
    if not check.inputs:
        raise ValueError("输入闭包为空")
    for path in check.inputs:
        if path not in hashes:
            hashes[path] = hashlib.sha256(path.read_bytes()).hexdigest()
    inputs = [(str(path), hashes[path], index.get(path)) for path in sorted(check.inputs)]
    return digest([1, check.id, check.layer, check.command, check.cases, versions, inputs])


def evidence_details(check, output):
    if check.id == "fixed":
        result = json.loads(output)
        if type(result.get("executed")) is int and result["executed"] == check.cases and result.get("failure_id") is False:
            items = []
            for row in result.get("results", []):
                if not isinstance(row, dict):
                    continue
                passed = row.get("failure_id") is False
                items.append({"id": row.get("id"), "status": "passed" if passed else "failed",
                              "passed": passed, "assertions": row.get("assertions")})
            return result.get("assertions", 0), items
        return 0, []
    elif check.id == "agnesse":
        match = re.search(r"AgNesse 业务规格：(\d+) 页通过，(\d+) 个断言", output)
        if match and int(match[1]) == check.cases:
            detail = re.search(r"AgNesse 逐项明细：(\[[^\r\n]*\])", output)
            try:
                items = json.loads(detail[1]) if detail else []
            except ValueError:
                items = []
            return int(match[2]), items
        return 0, []
    elif check.id == "emmy":
        return int("emmylua: 门禁通过" in output), []
    else:
        match = re.search(r"(\d+) successes / 0 failures / 0 errors / 0 pending : [\d.]+ seconds\s*$", output)
        if match:
            return int(match[1]), []
    return 0, []


def evidence(check, output):
    return evidence_details(check, output)[0]


def invoke(command, timeout, data=None, *, merge_errors=False):
    if timeout <= 0:
        raise ValueError(f"验证超时：{command}")
    errors_pipe = subprocess.STDOUT if merge_errors else subprocess.PIPE
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors_pipe,
                          start_new_session=os.name != "nt") as process:
        try:
            output, errors = process.communicate(data, timeout=timeout)
        except subprocess.TimeoutExpired as error:
            if os.name == "nt":
                subprocess.run(["taskkill", "/T", "/F", "/PID", str(process.pid)], capture_output=True)
            else:
                os.killpg(process.pid, signal.SIGKILL)
            process.kill()
            raise ValueError(f"验证超时：{command}") from error
    if process.returncode:
        detail = (output + (errors or b"")).decode("utf-8", "replace")[-4000:]
        raise ValueError(f"{command} 退出码 {process.returncode}：" + detail)
    return output.decode("utf-8")


def publish(store, key, count):
    store.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=store.parent, delete=False) as temp:
        temp.write(json.dumps({"key": key, "count": count}).encode())
    os.replace(temp.name, store)


def reuse(store, key):
    try:
        record = json.loads(store.read_bytes())
    except (FileNotFoundError, ValueError):
        return 0
    if isinstance(record, dict) and record.get("key") == key:
        count = record.get("count")
        if type(count) is int and count > 0:
            return count
    return 0


def inventory(deadline):
    output = invoke(["git", "ls-files", "--cached", "--stage", "--others", "--exclude-standard", "-z"],
                    deadline - time.monotonic())
    names = output.removesuffix("\0").split("\0")
    if not output or any("\n" in name or name.count("\t") > 1 for name in names):
        raise ValueError("无法识别的 Git 文件清单")
    entries = {}
    for name in names:
        meta, _, rel = name.rpartition("\t")
        path = Path(rel)
        if path in entries:
            raise ValueError(f"存在未解决冲突或重复索引项：{rel}")
        entries[path] = meta
    return entries


def snapshot_inputs(files):
    return {path: hashlib.sha256(path.read_bytes()).hexdigest() for path in files}


def execute(checks, root, *, no_cache=False, versions="", timeout=120, snapshot=None, files=None):
    if not checks or len({check.id for check in checks}) != len(checks):
        raise ValueError("检查为空或重复")
    deadline = time.monotonic() + timeout
    stores = {check.id: root / check.owner() / digest(check.id) for check in checks}
    before = snapshot_inputs(files or {}) if snapshot is None else snapshot
    keys = {}

    def run(check):
        start = time.monotonic()
        count = 0 if no_cache or check.uncertain else reuse(stores[check.id], keys[check.id])
        cached = count > 0
        if not cached:
            output = invoke(check.command, deadline - start)
            count, items = evidence_details(check, output)
            if type(count) is not int or count <= 0:
                raise ValueError(f"{check.id} 证据缺失或空断言：{output[-500:]}")
        else:
            items = []
        result = {"id": check.id, "cached": cached, "count": count, "seconds": round(time.monotonic() - start, 4)}
        if check.layer == "L2":
            result["cases"] = check.cases
            result["items"] = items
        return result

    try:
        for check in checks:
            keys[check.id] = fingerprint(check, versions, before, files or {})
        with ThreadPoolExecutor(max_workers=4) as pool:
            results = list(pool.map(run, checks))
        after = {}
        for check in checks:
            if fingerprint(check, versions, after, files or {}) != keys[check.id]:
                raise ValueError(f"运行期间输入漂移：{check.id}")
        if files is not None and (inventory(deadline) != files or any(
                hashlib.sha256(path.read_bytes()).hexdigest() != before[path]
                for path in files if path not in after)):
            raise ValueError("运行期间仓库输入漂移")
        if time.monotonic() > deadline:
            raise ValueError("验证超时")
        for check, result in zip(checks, results):
            if check.uncertain:
                stores[check.id].unlink(missing_ok=True)
            elif not no_cache and not result["cached"]:
                publish(stores[check.id], keys[check.id], result["count"])
        return results
    except BaseException:
        for store in stores.values():
            store.unlink(missing_ok=True)
        raise
