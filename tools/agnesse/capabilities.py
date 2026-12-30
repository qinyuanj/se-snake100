import json
from pathlib import Path
import shutil
import tempfile

from results import SpecFailure, execute, require
from scenarios import SCENARIOS
from suite import PAGES, REPO, check, page_file


PROBES = REPO / "tests/agnesse/pages"
POSITIVE = {"Bridge.Concurrent": 1, "Bridge.Tables": 9}


def expect_rejection(action, diagnostic):
    try:
        action()
    except SpecFailure as failure:
        require(diagnostic in str(failure), f"预期 {diagnostic}，实际 {failure}")
    else:
        raise SpecFailure(f"预期 {diagnostic}，实际通过")


def positives(evidence):
    execution = execute(REPO, PROBES, "Bridge?suite", evidence)
    execution.verify(POSITIVE)
    concurrent = next(page for page in execution.run["pages"] if page["path"] == "Bridge.Concurrent")
    cell = concurrent["blocks"][0]["rows"][1]["cells"][1]
    require(cell["actual"] == "4 trials" and cell["status"] == "pass",
            "CAPABILITY_LANES: 两路并发未完成四次 rendezvous")


def negatives(evidence):
    for name, diagnostic, evidence_text in (
        ("Empty", "SPEC_EMPTY_ASSERTIONS", None),
        ("Exception", "SPEC_ASSERTION", "PROBE_INTENTIONAL_ERROR"),
        ("WorkerExit", "SPEC_TRANSPORT", "LUA_BRIDGE_EOF"),
        ("BrokenSlim", "SPEC_TRANSPORT", None),
    ):
        path = f"Bridge.Failures.{name}"
        execution = execute(REPO, PROBES, f"{path}?test", evidence)
        expect_rejection(lambda: execution.verify({path: 1}), diagnostic)
        if evidence_text:
            require(evidence_text in json.dumps(execution.run), f"CAPABILITY_FAILURE: 缺少 {evidence_text}")
        if name == "BrokenSlim":
            servers = execution.run["servers"]
            require(any(server["exitCode"] == 23 for server in servers)
                    and any((server["launchFailure"] or {}).get("kind") == "LAUNCH_FAILURE" for server in servers),
                    "CAPABILITY_FAILURE: 缺少 Slim 启动失败及进程退出码")
        require(execution.code != 0, f"CAPABILITY_FAILURE: {path} 意外以 0 退出")
    empty = execute(REPO, PROBES, "Zero?suite", evidence)
    expect_rejection(lambda: empty.verify(POSITIVE), "SPEC_ZERO_CASES")


def shrinking(evidence):
    path = "Bridge.Failures.Shrink"
    execution = execute(REPO, PROBES, f"{path}?test", evidence)
    execution.require_transport()
    (page,) = execution.require_pages([path])
    require(execution.code != 0 and page["status"] == "fail", "CAPABILITY_SHRINK: 缩减不是失败")
    prop, sequence = page["blocks"]
    check_shrink(prop, "trial 1 of 30 drew 112; shrunk", ["50", "false"])
    check_shrink(sequence, "trial 2 of 8 drew open, block, release, release; step 3 release; shrunk",
                 ["release", "phase=blocked", "", "ok"])
    executed = [row["cells"][0]["actual"] for row in sequence["rows"] if row["cells"][0]["actual"]]
    require(executed == ["open", "block", "release"], f"CAPABILITY_SHRINK: 缩减后的序列为 {executed}")


def check_shrink(block, trace, last_values):
    rows = block["rows"]
    require(rows[1]["cells"][1]["actual"] == trace, f"CAPABILITY_SHRINK: {block['name']} 未保留原始反例")
    cells = rows[-1]["cells"]
    require([cell["actual"] for cell in cells] == last_values and cells[-1]["status"] == "fail",
            f"CAPABILITY_SHRINK: {block['name']} 缩减后没有保留对应失败")


def integrity():
    with tempfile.TemporaryDirectory(prefix="se-agnesse-guard-") as directory:
        repo = Path(directory)
        folder = repo / PAGES
        shutil.copytree(REPO / PAGES, folder)
        for scenario in SCENARIOS:
            check_integrity(repo, page_file(folder, scenario.page))


def check_integrity(repo, page):
    original = page.read_text(encoding="utf-8")
    page.unlink()
    expect_rejection(lambda: check(repo), "SPEC_MISSING")
    page.write_text(original.replace('"type": "test"', '"type": "test", "prune": true', 1), encoding="utf-8")
    expect_rejection(lambda: check(repo), "SPEC_DISABLED")
    page.write_text(original.replace("| check |", "| show |"), encoding="utf-8")
    expect_rejection(lambda: check(repo), "SPEC_ASSERTION_FLOOR")
    page.write_text(original, encoding="utf-8")


def isolation(evidence):
    suite, inventory = check()
    expected = dict(inventory)
    with tempfile.TemporaryDirectory(prefix="se-agnesse-isolation-") as directory:
        pages = Path(directory)
        suite_file = pages / f"{suite}.md"
        shutil.copytree(REPO / PAGES, pages, dirs_exist_ok=True)
        for path, minimum in inventory.items():
            source = page_file(pages, path)
            shutil.copyfile(source, source.with_stem(source.stem + "Repeat"))
            expected[path + "Repeat"] = minimum
        sequential = execute(REPO, pages, f"{suite}?suite", evidence, "isolation-sequential")
        sequential.verify(expected)
        require(len(sequential.run["servers"]) == 1, "CAPABILITY_REUSE: 未在同一工作进程重跑购买规格")
        header = suite_file.read_text(encoding="utf-8").replace('"type": "suite"', '"type": "suite", "parallel": 2', 1)
        suite_file.write_text(header, encoding="utf-8")
        parallel = execute(REPO, pages, f"{suite}?suite", evidence, "isolation-parallel")
        parallel.verify(expected)
        require(len(parallel.run["servers"]) == 2, "CAPABILITY_ISOLATION: 未并行运行两个购买场景")


def capabilities(evidence):
    positives(evidence)
    negatives(evidence)
    shrinking(evidence)
    integrity()
    isolation(evidence)
    print("AgNesse 能力：表型/符号/异常、管道双 lane、属性与序列缩减、失败关闭、规格守卫、场景复用与隔离均通过")
