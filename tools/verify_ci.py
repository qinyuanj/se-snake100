import argparse
import json
import os
from pathlib import Path
import re
import sys
import time

from .verification_gate import LANES, PYTHON_SUITES, RACE, check_results, render_summary, require, targets
from .verification_runner import Check, digest, evidence, inventory, invoke, snapshot_inputs
from .verify import executable, names, validate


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
        command = (str(executable("lua")), "tools/fast_runner.lua", "--run=full", "--compact", name)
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
        source.parent.mkdir(parents=True, exist_ok=True)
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
    require(passed, f"{lane} 没有适用的必跑项")
    require(before == inputs(), f"{lane} 运行期间输入漂移")
    report = {"lane": lane, "sha": sha, "plan_digest": digest(document), "passed": passed}
    result.write_text(json.dumps(report, sort_keys=True), encoding="utf-8")
    return document


def stage_outputs(document):
    required = {entry["id"] for entry in document["plan"]["items"] if entry["required"]}
    flags = {
        "run_unit": "unit" in required,
        "run_agnesse": "agnesse" in required,
        "run_fixed": "fixed" in required,
        "run_special": bool(required.intersection(LANES["special"])),
        "run_mutation": "mutation" in required,
        "run_deep": bool(required.intersection(LANES["deep"])),
        "run_transport": "transport" in required,
    }
    return {key: ("true" if value else "false") for key, value in flags.items()}


def parse_args():
    parser = argparse.ArgumentParser(description="执行 CI 分阶段验证车道")
    subparsers = parser.add_subparsers(dest="command", required=True)
    lane = subparsers.add_parser("lane")
    lane.add_argument("--lane", choices=tuple(LANES), required=True)
    lane.add_argument("--event", choices=("pull_request", "push", "schedule"), required=True)
    lane.add_argument("--files-nul", type=Path, required=True)
    lane.add_argument("--sha", required=True)
    lane.add_argument("--plan", type=Path, required=True)
    lane.add_argument("--output", type=Path, required=True)
    lane.add_argument("--github-output", type=Path)
    lane.add_argument("--summary-file", type=Path)
    return parser.parse_args()


def main():
    os.environ.update(PYTHONUTF8="1", PYTHONDONTWRITEBYTECODE="1")
    opts = parse_args()
    paths = names(opts.files_nul.read_bytes().decode("utf-8"))
    document = run_lane(opts.lane, opts.event, paths, opts.sha, opts.plan, opts.output)
    if opts.github_output:
        lines = "".join(f"{key}={value}\n" for key, value in stage_outputs(document).items())
        with opts.github_output.open("a", encoding="utf-8") as handle:
            handle.write(lines)
    if opts.summary_file:
        with opts.summary_file.open("a", encoding="utf-8") as handle:
            handle.write(render_summary(document, heading=f"### Stage `{opts.lane}` 验证清单"))


if __name__ == "__main__":
    try:
        main()
    except (KeyError, TypeError, ValueError, OSError) as error:
        sys.exit(f"CI 车道阻断：{error}")
