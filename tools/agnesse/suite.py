import json
from pathlib import Path

from results import SpecFailure, execute, require


REPO = Path(__file__).resolve().parents[2]
PAGES = Path("specs/agnesse")
PAID_QUEUE_PAGE = "ReviveShop.PurchasePaidQueue"
PAID_QUEUE_CONFLICT = "PURCHASE-PAID-QUEUE-C-CONFLICT"
PAID_QUEUE_ROW = ("check", "receipt at;", "2")


def page_file(folder, path):
    return folder.joinpath(*path.split(".")).with_suffix(".md")


def metadata(file, page_type):
    require(file.is_file(), f"SPEC_MISSING: {file}")
    text = file.read_text(encoding="utf-8").lstrip()
    front, end = json.JSONDecoder().raw_decode(text)
    require(front.get("type") == page_type and not front.get("prune", False),
            f"SPEC_DISABLED: {file}")
    return front, text[end:]


def check(repo=REPO):
    folder = repo / PAGES
    manifest = json.loads((folder / "manifest.json").read_text(encoding="utf-8"))
    suite, pages = manifest["suite"], manifest["pages"]
    require(pages, "SPEC_ZERO_CASES: 规格清单为空")
    require(PAID_QUEUE_PAGE in pages, f"SPEC_MISSING: {PAID_QUEUE_PAGE} 未登记")
    metadata(folder / f"{suite}.md", "suite")
    expected = {}
    for path, entry in pages.items():
        file = page_file(folder, path)
        front, source = metadata(file, "test")
        require({entry["tag"], entry["domain"]} <= set(front.get("tags", [])), f"SPEC_DOMAIN: {file}")
        minimum = entry["min_assertions"]
        require(minimum > 0 and source.count("\n| check |") >= minimum,
                f"SPEC_ASSERTION_FLOOR: {file} 缺少可审查断言")
        if path == PAID_QUEUE_PAGE:
            prefix = "| " + " | ".join(PAID_QUEUE_ROW) + " | "
            require(source.count("\n" + prefix) == 1 and f"`{PAID_QUEUE_CONFLICT}`" in source,
                    f"SPEC_MISSING: {PAID_QUEUE_CONFLICT}")
        expected[path] = minimum
    return suite, expected


def business_run(repo, evidence, label=None):
    suite, expected = check(repo)
    return execute(repo, repo / PAGES, f"{suite}?suite", evidence, label), expected


def conflict_cell(execution):
    for page in execution.run["pages"]:
        if page["path"] == PAID_QUEUE_PAGE:
            for block in page["blocks"]:
                for row in block["rows"]:
                    cells = row["cells"]
                    if len(cells) == 4 and tuple(cell["value"] for cell in cells[:3]) == PAID_QUEUE_ROW:
                        return cells[3]
    return None


def verify_business(execution, expected):
    try:
        return execution.verify(expected)
    except SpecFailure as failure:
        cell = conflict_cell(execution)
        if cell and cell["status"] == "fail":
            raise SpecFailure(f"{PAID_QUEUE_CONFLICT}：预期 {cell['expected']}，实际 {cell['actual']}；"
                              f"{failure}") from failure
        raise
