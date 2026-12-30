import json
from pathlib import Path

from results import SpecFailure, execute, require
from scenarios import SCENARIOS


REPO = Path(__file__).absolute().parents[2]
PAGES = Path("specs/agnesse")


def page_file(folder, path):
    return folder.joinpath(*path.split(".")).with_suffix(".md")


def metadata(file, page_type):
    require(file.is_file(), f"SPEC_MISSING: {file}")
    text = file.read_text(encoding="utf-8").lstrip()
    front, end = json.JSONDecoder().raw_decode(text)
    require(front.get("type") == page_type and not front.get("prune", False),
            f"SPEC_DISABLED: {file}")
    return front, text[end:]


def check_page(file, entry):
    front, source = metadata(file, "test")
    require({entry["tag"], entry["domain"]} <= set(front.get("tags", [])), f"SPEC_DOMAIN: {file}")
    minimum = entry["min_assertions"]
    require(type(minimum) is int, f"SPEC_ASSERTION_FLOOR: {file} 下限不是整数")
    require(minimum > 0, f"SPEC_ASSERTION_FLOOR: {file} 下限必须为正")
    require(source.count("\n| check |") >= minimum, f"SPEC_ASSERTION_FLOOR: {file} 缺少可审查断言")
    return minimum, source


def check_critical(sources, scenario):
    source = sources.get(scenario.page)
    require(source is not None, f"SPEC_MISSING: {scenario.page} 未登记")
    row = "| " + " | ".join(scenario.row) + " |"
    require(source.splitlines().count(row) == 1, f"SPEC_MISSING: {scenario.id} 断言行缺失或重复")
    require(f"`{scenario.id}`" in source, f"SPEC_MISSING: {scenario.id} 缺少标识")


def check(repo=REPO):
    folder = repo / PAGES
    manifest = json.loads((folder / "manifest.json").read_text(encoding="utf-8"))
    suite, pages = manifest["suite"], manifest["pages"]
    require(pages, "SPEC_ZERO_CASES: 规格清单为空")
    metadata(folder / f"{suite}.md", "suite")
    expected, sources = {}, {}
    for path, entry in pages.items():
        expected[path], sources[path] = check_page(page_file(folder, path), entry)
    for scenario in SCENARIOS:
        check_critical(sources, scenario)
    return suite, expected


def business_run(repo, evidence, label=None):
    suite, expected = check(repo)
    return execute(repo, repo / PAGES, f"{suite}?suite", evidence, label), expected


def page_cells(page):
    for block in page["blocks"]:
        for row in block["rows"]:
            yield row["cells"]


def matches_row(cells, row):
    if len(cells) != len(row):
        return False
    return tuple(cell["value"] for cell in cells[:-1]) + (cells[-1]["expected"],) == row


def critical_cell(page, scenario):
    matches = [cells[-1] for cells in page_cells(page) if matches_row(cells, scenario.row)]
    require(len(matches) == 1, f"SPEC_REPORT: {scenario.id} 结果行缺失或重复")
    return matches[0]


def critical_failure(execution):
    pages = {page["path"]: page for page in execution.run["pages"]}
    for scenario in SCENARIOS:
        for cells in page_cells(pages.get(scenario.page, {"blocks": []})):
            if matches_row(cells, scenario.row) and cells[-1]["status"] == "fail":
                cell = cells[-1]
                return f"{scenario.id}：预期 {cell['expected']}，实际 {cell['actual']}"
    return None


def verify_business(execution, expected):
    try:
        return execution.verify(expected)
    except SpecFailure as failure:
        diagnostic = critical_failure(execution)
        if diagnostic:
            raise SpecFailure(f"{diagnostic}；{failure}") from failure
        raise
