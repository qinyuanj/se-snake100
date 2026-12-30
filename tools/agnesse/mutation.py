import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

from results import require
from scenarios import SCENARIOS
from suite import REPO, business_run, critical_cell, verify_business


def apply_mutation(repo, scenario):
    path = repo / scenario.target
    source = path.read_text(encoding="utf-8")
    require(source.count(scenario.guard) == 1, f"MUTATION_ANCHOR: {scenario.id} 缺失唯一变异锚点")
    path.write_text(source.replace(scenario.guard, scenario.replacement), encoding="utf-8")


def verify_baseline(execution, scenario):
    page = next(item for item in execution.run["pages"] if item["path"] == scenario.page)
    cell = critical_cell(page, scenario)
    require(cell["status"] == "pass", f"MUTATION_BASELINE: {scenario.id} 未通过")
    require(cell["actual"] == scenario.row[-1], f"MUTATION_BASELINE: {scenario.id} 实测值错误")


def verify_page(page, minimum):
    counts = page["counts"]
    require(not any(counts[key] for key in ("exceptions", "tableFailures", "ignored")), f"MUTATION_INVALID: {counts}")
    require(counts["right"] + counts["wrong"] >= minimum, f"MUTATION_INVALID: 断言不足 {page['path']}")


def verify_mutant(execution, expected, scenario):
    execution.require_transport()
    require(execution.run["servers"], "MUTATION_INVALID: 未执行 Slim")
    require(execution.code != 0, "MUTATION_INVALID: 变异版退出码为零")
    pages = execution.require_pages(expected)
    for page in pages:
        verify_page(page, expected[page["path"]])
    page = next(item for item in pages if item["path"] == scenario.page)
    require(page["status"] == "fail", f"MUTANT_SURVIVED: {scenario.id} 所在页未失败")
    cell = critical_cell(page, scenario)
    require(cell["status"] == "fail", f"MUTANT_SURVIVED: {scenario.id} 断言未失败")
    require(cell["actual"] == scenario.actual, f"MUTATION_INVALID: {scenario.id} 实际 {cell['actual']}")


def execute_dst(repo, *args):
    command = [os.environ.get("SE_AGNESSE_LUA", "lua"), "tools/dst.lua", *args]
    return subprocess.run(command, cwd=repo, capture_output=True, encoding="utf-8", timeout=60)


def verify_fixed_baseline():
    result = execute_dst(REPO, "fixed")
    require(result.returncode == 0, f"MUTATION_BASELINE: DST {result.stdout} {result.stderr}")
    entries = {entry["id"] for entry in json.loads(result.stdout)["results"]}
    required = {fixed.seed_file for scenario in SCENARIOS for fixed in scenario.fixed}
    require(required <= entries, f"MUTATION_BASELINE: {sorted(required - entries)} 未执行")


def verify_fixed_mutant(repo, fixed, evidence):
    result = execute_dst(repo, "run", f"specs/dst/{fixed.seed_file}.json", "mutation-dst-trace.json")
    if evidence:
        (evidence / f"mutation-dst-{fixed.seed_file}.json").write_text(result.stdout, encoding="utf-8")
    require(result.returncode == 1, f"MUTATION_INVALID: DST {result.returncode} {result.stderr}")
    trace = json.loads(result.stdout)
    failure_id = f"expect:{fixed.assertion}:{fixed.field}"
    require(trace["failure_id"] == failure_id, f"MUTATION_INVALID: DST 实际 {trace['failure_id']}，预期 {failure_id}")
    require(trace["observations"][-1][fixed.field] == fixed.actual, f"MUTATION_INVALID: DST {failure_id} 实测值错误")
    print(f"DST 定向变异已捕获 {fixed.seed_file}/{failure_id}：实际 {fixed.actual}")


def run_mutant(scenario, evidence):
    with tempfile.TemporaryDirectory(prefix="se-agnesse-mutant-", dir=REPO) as directory:
        copy = Path(directory)
        for folder in ("common", "server", "client", "data", "tests", "tools", "specs"):
            shutil.copytree(REPO / folder, copy / folder, ignore=shutil.ignore_patterns("__pycache__"))
        apply_mutation(copy, scenario)
        execution, expected = business_run(copy, evidence, f"mutation-{scenario.label}")
        verify_mutant(execution, expected, scenario)
        print(f"AgNesse 定向变异已捕获 {scenario.id}：预期 {scenario.row[-1]}，实际 {scenario.actual}")
        for fixed in scenario.fixed:
            verify_fixed_mutant(copy, fixed, evidence)


def mutate(evidence):
    baseline, expected = business_run(REPO, evidence, "mutation-baseline")
    verify_business(baseline, expected)
    verify_fixed_baseline()
    for scenario in SCENARIOS:
        verify_baseline(baseline, scenario)
    for scenario in SCENARIOS:
        run_mutant(scenario, evidence)
