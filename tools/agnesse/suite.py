import json
from pathlib import Path

from results import execute, require


REPO = Path(__file__).resolve().parents[2]
PAGES = Path("specs/agnesse")


def metadata(file, page_type):
    require(file.is_file(), f"SPEC_MISSING: {file}")
    front, end = json.JSONDecoder().raw_decode(file.read_text(encoding="utf-8").lstrip())
    require(front.get("type") == page_type and not front.get("prune", False),
            f"SPEC_DISABLED: {file}")
    return front, end


def check(repo=REPO):
    folder = repo / PAGES
    manifest = json.loads((folder / "manifest.json").read_text(encoding="utf-8"))
    suite, pages = manifest["suite"], manifest["pages"]
    require(pages, "SPEC_ZERO_CASES: 规格清单为空")
    metadata(folder / f"{suite}.md", "suite")
    expected = {}
    for path, entry in pages.items():
        file = folder.joinpath(*path.split(".")).with_suffix(".md")
        front, end = metadata(file, "test")
        require(entry["tag"] in front.get("tags", []), f"SPEC_DOMAIN: {file}")
        minimum = entry["min_assertions"]
        source = file.read_text(encoding="utf-8").lstrip()[end:]
        require(minimum > 0 and source.count("\n| check |") >= minimum,
                f"SPEC_ASSERTION_FLOOR: {file} 缺少可审查断言")
        expected[path] = minimum
    return suite, expected


def business_run(repo, evidence, label=None):
    suite, expected = check(repo)
    return execute(repo, repo / PAGES, f"{suite}?suite", evidence, label), expected
