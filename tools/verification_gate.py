import argparse
import json
from pathlib import Path
import sys

from .agnesse.scenarios import SCENARIOS
from .verification_runner import digest
from .verify import names, validate


LANES = {
    "static": ("static",),
    "unit": ("unit",),
    "agnesse": ("agnesse",),
    "fixed": ("fixed",),
    "special": ("mutation", "tla"),
    "deep": ("dst", "load", "integration", "transport"),
}
JOB_FOR_LANE = {lane: "plan" if lane == "static" else lane for lane in LANES}
RACE = "specs/exploration/payment-race.json"
LOAD = "tests/integration/performance_test.lua"
PYTHON_SUITES = {"tests/verification", "tests/agnesse"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def positive(number):
    return type(number) is int and number > 0


def assertion_floors(item, root):
    if item == "agnesse":
        pages = json.loads((root / "specs/agnesse/manifest.json").read_bytes())["pages"]
        return {name: page["min_assertions"] for name, page in pages.items()}
    seeds = json.loads((root / "specs/dst/manifest.json").read_bytes())
    return {name: seed["assertions"] for name, seed in seeds.items()}


def targets(document, item):
    files = document["files"]
    if item == "dst":
        return {RACE}
    if item == "load":
        return {LOAD}
    if item == "integration":
        running_load = any(entry["id"] == "load" and entry["required"] for entry in document["plan"]["items"])
        return set(files[item]) - ({LOAD} if running_load else set())
    if item == "transport":
        return set(files[item]) | PYTHON_SUITES | {"capabilities"}
    if item == "mutation":
        identities = {scenario.id for scenario in SCENARIOS}
        for scenario in SCENARIOS:
            for fixed in scenario.fixed:
                identities.add(f"{fixed.seed_file}/expect:{fixed.assertion}:{fixed.field}")
        return identities
    if item == "static":
        return {*files[item], "emmy"}
    if item == "unit":
        return set(files[item])
    if item in ("agnesse", "fixed"):
        return {item}
    raise ValueError(f"没有准入的执行器：{item}")


def check_results(document, item, results, root=Path(".")):
    expected = targets(document, item)
    require(expected and len(results) == len(expected) and {row["id"] for row in results} == expected,
            f"{item} 用例集合不完整或重复")
    for row in results:
        require(row.get("cached") is False and positive(row.get("count")), f"{item} 复用缓存或空断言")
        if item == "dst":
            budget = document["plan"]["dst_budget"]
            require(positive(budget) and row["budget"] == row["executed"] == len(row["seeds"]) == budget
                    and row["seeds"][0] == row["seed"] and row["count"] == row["assertions"] >= budget
                    and row["failure_id"] is False and "error" not in row, "探索失败或少跑")
        if item in ("agnesse", "fixed"):
            require(positive(row.get("cases")) and row["cases"] == document["files"][item]["cases"],
                    f"{item} 未执行完整清单")
            floors = assertion_floors(item, root)
            require(len(floors) == row["cases"] and all(map(positive, floors.values()))
                    and row["count"] >= sum(floors.values()), f"{item} 断言数低于清单或下限非法")
            for name, minimum in assertion_floors(item, Path(".")).items():
                require(floors.get(name, 0) >= minimum, f"{item}/{name} 缺失或断言下限低于可信版本")


def audit(document, reports, jobs, sha, root=Path(".")):
    validate(document, document["plan"]["paths"], root)
    required = {item["id"] for item in document["plan"]["items"] if item["required"]}
    require(set(jobs) == set(JOB_FOR_LANE.values()), f"上游作业集合不完整：{jobs}")
    require(set(reports) <= set(LANES), f"存在未知阶段证据：{sorted(set(reports) - set(LANES))}")
    expected_digest = digest(document)
    for lane, items in LANES.items():
        job_name = JOB_FOR_LANE[lane]
        needed = required.intersection(items)
        expected_status = "success" if needed else "skipped"
        actual_status = jobs[job_name]
        require(actual_status == expected_status,
                f"上游作业 {job_name} 状态异常：实际 {actual_status!r}，期望 {expected_status!r}")
        if not needed:
            require(lane not in reports, f"{lane} 应跳过却包含执行记录")
            continue
        require(lane in reports, f"缺少必跑阶段证据：{lane}")
        report = reports[lane]
        require(report["lane"] == lane and report["sha"] == sha and report["plan_digest"] == expected_digest,
                f"{lane} 提交或计划不匹配")
        passed = report["passed"]
        require(isinstance(passed, dict) and set(passed) == needed, f"{lane} 必跑项或跳过项不符")
        for item, results in passed.items():
            check_results(document, item, results, root)
    return sorted(required.difference(*LANES.values()))


def render_summary(document, heading="### 验证计划与合并闸口核验"):
    lines = [heading, "", f"- 改动域：`{document['plan']['domain']}`（冷跑：`{document['plan']['cold']}`）", "",
             "| 检查项 | 验证层 | 判定 | 依据 |", "|---|---|---|---|"]
    for entry in document["plan"]["items"]:
        decision = "必跑" if entry["required"] else "合法跳过"
        lines.append(f"| `{entry['id']}` | `{entry['layer']}` | {decision} | {entry['reason']} |")
    return "\n".join(lines) + "\n"


def load_reports(artifacts_dir):
    reports = {}
    lanes = {f"verify-{job}": lane for lane, job in JOB_FOR_LANE.items()}
    for folder in artifacts_dir.glob("verify-*"):
        require(folder.name in lanes, f"未知制品：{folder.name}")
        reports[lanes[folder.name]] = json.loads((folder / "result.json").read_bytes())
    return reports


def parse_args():
    parser = argparse.ArgumentParser(description="Stage 3 唯一合并闸口（从受保护检出运行）")
    parser.add_argument("--event", choices=("pull_request", "push", "schedule"), required=True)
    parser.add_argument("--files-nul", type=Path, required=True)
    parser.add_argument("--candidate-root", type=Path, required=True)
    parser.add_argument("--artifacts-dir", type=Path, required=True)
    parser.add_argument("--sha", required=True)
    parser.add_argument("--jobs-json", type=Path, required=True)
    parser.add_argument("--repository", default="")
    parser.add_argument("--pr-number", type=int, default=0)
    parser.add_argument("--pr-author-id", type=int, default=0)
    parser.add_argument("--summary-file", type=Path)
    return parser.parse_args()


def main():
    from .verification_device import sanitize_candidate, verify_devices
    from .verify_ci import resolve

    opts = parse_args()
    sanitize_candidate(opts.candidate_root)
    paths = names(opts.files_nul.read_bytes().decode("utf-8"))
    document = resolve(opts.event, paths, opts.candidate_root)
    jobs = json.loads(opts.jobs_json.read_text(encoding="utf-8"))
    for entry in document["plan"]["items"]:
        decision = "必跑" if entry["required"] else "合法跳过"
        print(f"{decision} {entry['id']} ({entry['layer']}): {entry['reason']}", flush=True)
    summary = render_summary(document)
    if opts.summary_file:
        with opts.summary_file.open("a", encoding="utf-8") as handle:
            handle.write(summary)
    original = json.loads((opts.artifacts_dir / "verify-plan/plan.json").read_bytes())
    require(digest(original) == digest(document), "Stage 0 计划与独立重算不符")
    reports = load_reports(opts.artifacts_dir)
    device_tiers = audit(document, reports, jobs, opts.sha, opts.candidate_root)
    print("离线证据核验通过，待核实机档位：", device_tiers, flush=True)
    if device_tiers:
        pr = {"number": opts.pr_number, "user": {"id": opts.pr_author_id}}
        verified = verify_devices(opts.candidate_root, device_tiers, opts.repository, pr, verifier_root=Path.cwd())
        for record in verified:
            print("已核实机回执：", record, flush=True)
    print("gate 校验通过", flush=True)


if __name__ == "__main__":
    try:
        main()
    except (KeyError, TypeError, ValueError, OSError) as error:
        sys.exit(f"gate 阻断：{error}")
