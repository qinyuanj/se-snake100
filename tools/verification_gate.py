import argparse
import json
import os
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
TRUSTED_ENTRIES = (
    ".github/workflows/test.yml",
    ".github/actions/verify-lane/action.yml",
    ".github/actions/setup-ci-toolchain/action.yml",
    "tools/verification_gate.py",
    "tools/verify_ci.py",
    "tools/verification_runner.py",
    "tools/verify.py",
    "tools/verification.lua",
    "tools/ci_scope.lua",
    "tools/lua_scan.lua",
    "tools/sha256.lua",
    "tools/fast_runner.lua",
    "tools/cli.lua",
    "tools/emmylua.lua",
    "tools/verification_device.py",
    "tools/device_receipt.lua",
    "tools/dst.lua",
    "tools/agnesse/run.py",
    "tools/agnesse/results.py",
    "tools/agnesse/suite.py",
    "tools/agnesse/scenarios.py",
    "tools/agnesse/install.py",
    "tools/agnesse/mutation.py",
    "tools/agnesse/capabilities.py",
    "tools/agnesse/worker.lua",
    "tools/agnesse/bridge.py",
    "tools/agnesse/fixtures.py",
    "tools/agnesse/slim_entry.py",
    "tests/support/dst.lua",
)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def positive(number):
    return type(number) is int and number > 0


def device_gate_mode(event, environ=None):
    source = os.environ if environ is None else environ
    raw = source.get("SE_DEVICE_GATE_MODE")
    if raw is None:
        return "enforce"
    require(isinstance(raw, str), f"SE_DEVICE_GATE_MODE 非法：{raw!r}，仅允许 enforce 或 warn")
    mode = raw.strip() or "enforce"
    require(mode in ("enforce", "warn"), f"SE_DEVICE_GATE_MODE 非法：{raw!r}，仅允许 enforce 或 warn")
    require(mode != "warn" or event == "pull_request", "SE_DEVICE_GATE_MODE=warn 仅允许 pull_request")
    return mode


def verify_trusted_entries(candidate_root, trusted_root=Path(".")):
    for rel in TRUSTED_ENTRIES:
        try:
            expected = (trusted_root / rel).read_bytes()
        except OSError as error:
            raise ValueError(f"受信任检出缺少 {rel}：{error}") from error
        try:
            actual = (candidate_root / rel).read_bytes()
        except OSError as error:
            raise ValueError(
                f"候选缺少受保护执行入口或校验器 {rel}，须通过受保护 ci-verifier 独立复核并配置 SE_TRUSTED_VERIFIER") from error
        require(actual == expected,
                f"{rel} 与受信任检出不一致，须通过受保护 ci-verifier 独立复核并配置 SE_TRUSTED_VERIFIER")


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
            trusted = assertion_floors(item, Path("."))
            candidate = assertion_floors(item, root)
            require(set(candidate) == set(trusted), f"{item} 逐项清单与受信任版本不一致")
            for name, minimum in trusted.items():
                require(positive(minimum) and positive(candidate[name]) and candidate[name] >= minimum,
                        f"{item}/{name} 断言下限低于可信版本或清单非法")
            floors = {name: max(trusted[name], candidate[name]) for name in trusted}
            require(len(floors) == row["cases"] and row["count"] >= sum(floors.values()),
                    f"{item} 断言数低于清单或下限非法")
            items = row.get("items")
            require(isinstance(items, list) and len(items) == len(floors), f"{item} 缺少逐项实测明细或项数不符")
            seen, total = set(), 0
            for detail in items:
                require(isinstance(detail, dict), f"{item} 逐项实测明细格式非法")
                name = detail.get("id")
                require(isinstance(name, str) and name in floors and name not in seen,
                        f"{item}/{name} 缺失、重复或多余")
                seen.add(name)
                require(detail.get("status") in ("passed", "pass") and detail.get("passed", True) is True,
                        f"{item}/{name} 未通过")
                assertions = detail.get("assertions")
                require(positive(assertions) and assertions >= floors[name], f"{item}/{name} 断言数低于下限或非法")
                total += assertions
            require(seen == set(floors), f"{item} 逐项实测明细缺失")
            require(row["count"] == total, f"{item} 汇总断言数与逐项实测不符")


def audit(document, reports, jobs, sha, root=Path(".")):
    verify_trusted_entries(root, Path("."))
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
    mode = device_gate_mode(opts.event)
    sanitize_candidate(opts.candidate_root)
    verify_trusted_entries(opts.candidate_root, Path.cwd())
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
    waived = bool(device_tiers) and mode == "warn"
    if waived:
        tier_list = "、".join(f"`{tier}`" for tier in device_tiers)
        print(f"SE_DEVICE_GATE_MODE=warn：跳过 L4 实机核验，未核验档位：{tier_list}", flush=True)
        if opts.summary_file:
            with opts.summary_file.open("a", encoding="utf-8") as handle:
                handle.write("\n### 实机门禁过渡豁免\n\n"
                             "- 模式：`SE_DEVICE_GATE_MODE=warn`\n"
                             f"- 未核验 L4 档位：{tier_list}\n"
                             "- 仅离线证据核验通过，不代表实机验收通过；请在实机复核就绪后删除该仓库变量。\n")
    elif device_tiers:
        pr = {"number": opts.pr_number, "user": {"id": opts.pr_author_id}}
        verified = verify_devices(opts.candidate_root, device_tiers, opts.repository, pr, verifier_root=Path.cwd())
        for record in verified:
            print("已核实机回执：", record, flush=True)
    if waived:
        print("gate 离线核验通过（L4 实机档位由过渡开关暂缓）", flush=True)
    else:
        print("gate 校验通过", flush=True)


if __name__ == "__main__":
    try:
        main()
    except (KeyError, TypeError, ValueError, OSError) as error:
        sys.exit(f"gate 阻断：{error}")
