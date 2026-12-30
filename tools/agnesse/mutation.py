from pathlib import Path
import shutil
import tempfile

from results import require
from suite import PAID_QUEUE_CONFLICT, PAID_QUEUE_PAGE, REPO, business_run, conflict_cell, verify_business


TARGET = Path("server/gate/purchase.lua")
GUARD = "o.phase == PHASE.AWAITING_CHARGE and now >= o.deadline_s"
MUTANT = "(o.phase == PHASE.AWAITING_CHARGE or o.phase == PHASE.PERSISTING) and now >= o.deadline_s"


def apply_mutation(repo):
    path = repo / TARGET
    source = path.read_bytes()
    guard = GUARD.encode()
    require(source.count(guard) == 1, f"MUTATION_ANCHOR: {TARGET} 缺失唯一变异锚点")
    path.write_bytes(source.replace(guard, MUTANT.encode()))


def mutate(evidence):
    baseline, expected = business_run(REPO, evidence, "mutation-baseline")
    verify_business(baseline, expected)
    before = conflict_cell(baseline)
    require(before and before["status"] == "pass", f"MUTATION_BASELINE: 缺少 {PAID_QUEUE_CONFLICT}")
    with tempfile.TemporaryDirectory(prefix="se-agnesse-mutant-") as directory:
        copy = Path(directory)
        for folder in ("common", "server", "client", "data", "tests", "tools", "specs"):
            shutil.copytree(REPO / folder, copy / folder, ignore=shutil.ignore_patterns("__pycache__"))
        apply_mutation(copy)
        execution, _ = business_run(copy, evidence, "mutation-paid-queue")
    execution.require_transport()
    pages = execution.require_pages(expected)
    page = next(item for item in pages if item["path"] == PAID_QUEUE_PAGE)
    counts = page["counts"]
    require(not any(counts[key] for key in ("exceptions", "tableFailures", "ignored")),
            f"MUTATION_INVALID: {counts}")
    cell = conflict_cell(execution)
    require(execution.code != 0 and page["status"] == "fail" and cell and cell["status"] == "fail"
            and cell["expected"] == before["expected"] and cell["actual"] == "B:false:purchase_timeout",
            f"MUTANT_SURVIVED: 未以预期原因触发 {PAID_QUEUE_CONFLICT}，实际 {cell}")
    print(f"AgNesse 定向变异已捕获 {PAID_QUEUE_CONFLICT}："
          f"预期 {cell['expected']}，实际 {cell['actual']}")
