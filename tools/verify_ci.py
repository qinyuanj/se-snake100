import json
from pathlib import Path
import sys

from .verification_gate import LANES, check_results, require
from .verification_runner import digest, invoke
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


def run_lane(lane, event, paths, sha, source, output):
    output.mkdir(parents=True, exist_ok=True)
    result = output / "result.json"
    result.unlink(missing_ok=True)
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
        results = fast(item, event, paths, source, output)
        check_results(document, item, results)
        passed[item] = results
    report = {"lane": lane, "sha": sha, "plan_digest": digest(document), "passed": passed}
    result.write_text(json.dumps(report, sort_keys=True), encoding="utf-8")
