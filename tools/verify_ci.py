import json
from pathlib import Path
import re
import sys
import time

from .verification_gate import LANES, PYTHON_SUITES, RACE, check_results, require, targets
from .verification_runner import Check, digest, evidence, inventory, invoke, snapshot_inputs
from .verify import validate


def resolve(event, paths, root=Path(".")):
    paths = sorted(set(paths))
    request = json.dumps({"event": event, "paths": paths, "root": root.as_posix()})
    document = json.loads(invoke(["lua", "tools/verification.lua"], 60, request.encode()))
    validate(document, paths, root)
    require(document["plan"]["cold"] is (event != "pull_request"), "冷跑策略不一致")
    return document


def fast(item, event, paths, source, output):
    changes = output / "changes.nul"
    changes.write_bytes("".join(path + "\0" for path in paths).encode())
    command = [sys.executable, "tools/verify.py", "run", "--item", item, "--event", event,
               "--check-plan", source, "--files-nul", changes, "--no-cache", "--timeout", "600", "--json"]
    raw = invoke(command, 610)
    (output / f"{item}.json").write_text(raw, encoding="utf-8")
    result = json.loads(raw)
    require(result["item"] == item and result["plan_digest"] == digest(json.loads(source.read_bytes())),
            f"{item} 执行计划错配")
    return result["results"]


def explore(document, output):
    budget = document["plan"]["dst_budget"]
    command = ["lua", "tools/dst.lua", "explore", RACE, str(budget), output / "counterexample.json"]
    raw = invoke(command, 900)
    (output / "exploration.json").write_text(raw, encoding="utf-8")
    sample = json.loads(raw)
    return [{**sample, "id": RACE, "cached": False, "count": sample["assertions"]}]


def mutation_results(raw):
    return [{"id": name, "cached": False, "count": 1}
            for name in re.findall(r"^(?:AgNesse|DST) 定向变异已捕获 ([^：\n]+)：", raw, re.MULTILINE)]


def probe(name, output):
    print("执行", name, flush=True)
    if name in PYTHON_SUITES:
        raw = invoke([sys.executable, "-m", "unittest", "discover", "-s", name], 300, merge_errors=True)
        match = re.search(r"Ran (\d+) tests? in [\d.]+s\s+OK\s*$", raw)
        count = int(match[1]) if match else 0
    elif name == "capabilities":
        raw = invoke([sys.executable, "tools/agnesse/run.py", name, "--out", output], 600)
        count = int("AgNesse 能力：" in raw and "均通过" in raw)
    else:
        command = ("lua", "tools/fast_runner.lua", "--run=full", "--compact", name)
        raw = invoke(command, 180)
        count = evidence(Check(name, "L3", command, (Path(name),)), raw)
    (output / (name.replace("/", "-") + ".log")).write_text(raw, encoding="utf-8")
    require(count > 0, f"{name} 零用例或证据异常")
    return {"id": name, "cached": False, "count": count}


def offline(document, item, output):
    if item == "dst":
        return explore(document, output)
    if item == "mutation":
        raw = invoke([sys.executable, "tools/agnesse/run.py", "mutate", "--out", output], 900)
        (output / "mutation.log").write_text(raw, encoding="utf-8")
        return mutation_results(raw)
    return [probe(name, output) for name in sorted(targets(document, item))]


def inputs():
    files = inventory(time.monotonic() + 60)
    return files, snapshot_inputs(files)


def run_lane(lane, event, paths, sha, source, output):
    output.mkdir(parents=True, exist_ok=True)
    result = output / "result.json"
    result.unlink(missing_ok=True)
    before = inputs()
    document = resolve(event, paths)
    if lane == "static":
        source.write_text(json.dumps(document, sort_keys=True), encoding="utf-8")
    require(digest(json.loads(source.read_bytes())) == digest(document), "计划与独立改动集不一致")
    passed = {}
    for entry in document["plan"]["items"]:
        item = entry["id"]
        if lane == "static":
            print("必跑" if entry["required"] else "跳过", item, entry["reason"], flush=True)
        if not entry["required"] or item not in LANES[lane]:
            continue
        if entry["layer"] in ("special", "L3"):
            results = offline(document, item, output)
        else:
            results = fast(item, event, paths, source, output)
        check_results(document, item, results)
        passed[item] = results
    require(before == inputs(), f"{lane} 运行期间输入漂移")
    report = {"lane": lane, "sha": sha, "plan_digest": digest(document), "passed": passed}
    result.write_text(json.dumps(report, sort_keys=True), encoding="utf-8")
