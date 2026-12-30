from pathlib import Path

from .verification_runner import digest
from .verify import validate


LANES = {
    "static": ("static",),
    "unit": ("unit",),
    "agnesse": ("agnesse",),
    "fixed": ("fixed",),
    "special": ("mutation", "tla"),
    "deep": ("dst", "load", "integration", "transport"),
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def positive(number):
    return type(number) is int and number > 0


def targets(document, item):
    files = document["files"]
    if item == "static":
        return {*files[item], "emmy"}
    if item == "unit":
        return set(files[item])
    if item in ("agnesse", "fixed"):
        return {item}
    raise ValueError(f"没有准入的执行器：{item}")


def check_results(document, item, results):
    expected = targets(document, item)
    require(expected and len(results) == len(expected) and {row["id"] for row in results} == expected,
            f"{item} 用例集合不完整或重复")
    for row in results:
        require(row.get("cached") is False and positive(row.get("count")), f"{item} 复用缓存或空断言")
        if item in ("agnesse", "fixed"):
            require(positive(row.get("cases")) and row["cases"] == document["files"][item]["cases"],
                    f"{item} 未执行完整清单")


def audit(document, reports, jobs, sha, root=Path(".")):
    require(jobs == dict.fromkeys(("plan", "fast", "deep"), "success"), f"上游未全部通过：{jobs}")
    validate(document, document["plan"]["paths"], root)
    required = {item["id"] for item in document["plan"]["items"] if item["required"]}
    require(reports.keys() == LANES.keys(), "阶段证据缺失或多余")
    expected_digest = digest(document)
    for lane, items in LANES.items():
        report = reports[lane]
        require(report["lane"] == lane and report["sha"] == sha and report["plan_digest"] == expected_digest,
                f"{lane} 提交或计划不匹配")
        passed = report["passed"]
        require(passed.keys() == required.intersection(items), f"{lane} 必跑项或跳过项不符")
        for item, results in passed.items():
            check_results(document, item, results)
    return sorted(required.difference(*LANES.values()))
