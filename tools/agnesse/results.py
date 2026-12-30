from dataclasses import dataclass
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from install import installed, runtime_path


class SpecFailure(ValueError):
    pass


def require(condition, message):
    if not condition:
        raise SpecFailure(message)


@dataclass
class Execution:
    code: int
    run: dict

    def require_transport(self):
        servers = self.run["servers"]
        bad = [server for server in servers if server["exceptions"] or server["launchFailure"]
               or server["exitCode"] != 0]
        require(not bad, f"SPEC_TRANSPORT: {bad}")

    def require_pages(self, expected):
        pages = self.run["pages"]
        paths = [page["path"] for page in pages]
        require(paths, "SPEC_ZERO_CASES: 规格运行没有任何用例")
        require(sorted(paths) == sorted(expected), f"SPEC_PAGES: 实际 {paths}，要求 {list(expected)}")
        return pages

    def verify(self, expected):
        self.require_transport()
        pages = self.require_pages(expected)
        for page in pages:
            counts = page["counts"]
            path = page["path"]
            require(counts["right"] + counts["wrong"] > 0 or page["status"] == "error",
                    f"SPEC_EMPTY_ASSERTIONS: {path} 没有断言")
            require(page["status"] == "pass" and not any(counts[key] for key in
                    ("wrong", "ignored", "exceptions", "tableFailures")),
                    f"SPEC_ASSERTION: {path} {counts} {failure_details(page)}")
            require(counts["right"] >= expected[path],
                    f"SPEC_ASSERTION_FLOOR: {path} {counts['right']} < {expected[path]}")
        require(self.run["servers"] and self.code == 0, f"SPEC_RUNNER: AgNesse 退出码 {self.code}")
        return self.run["counts"]["right"]


def failure_details(page):
    failures = []
    for block in page["blocks"]:
        for row in block["rows"]:
            for cell in row["cells"]:
                if cell["status"] in ("fail", "error"):
                    failures.append({"table": block["name"], "row": cell["row"],
                                     "expected": cell["expected"], "actual": cell["actual"],
                                     "error": cell["error"]})
    return failures


def page_records(execution):
    records = []
    for page in sorted(execution.run["pages"], key=lambda item: item["path"]):
        counts = page["counts"]
        passed = page["status"] == "pass" and not any(counts[key] for key in
            ("wrong", "ignored", "exceptions", "tableFailures"))
        status = "passed" if passed else (page["status"] if page["status"] != "pass" else "failed")
        records.append({"id": page["path"], "status": status, "passed": passed, "assertions": counts["right"]})
    return records


def java():
    home = os.environ.get("JAVA_HOME")
    return str(Path(home) / "bin" / ("java.exe" if os.name == "nt" else "java")) if home else "java"


def execute(repo, pages, query, evidence=None, label=None):
    runtime = runtime_path()
    require(installed(runtime), "缺少锁版 AgNesse，请先运行 install")
    environment = {**os.environ, "SE_AGNESSE_RUNTIME": str(runtime), "SE_AGNESSE_PYTHON": sys.executable}
    with tempfile.TemporaryDirectory(prefix="se-agnesse-") as directory:
        stage = Path(directory)
        shutil.copytree(pages, stage / "AgNesseRoot")
        result_file = stage / "result.json"
        log_file = stage / "runner.log"
        command = [java(), "-Dfile.encoding=UTF-8", "-jar", str(runtime / "agnesse.jar"),
                   "-d", str(stage), "-c", query, "-b", str(result_file)]
        try:
            with log_file.open("wb") as output:
                process = subprocess.run(command, cwd=repo, env=environment, timeout=60,
                                         stdout=output, stderr=subprocess.STDOUT)
        finally:
            if evidence:
                evidence.mkdir(parents=True, exist_ok=True)
                name = label or query.split("?")[0]
                shutil.copyfile(log_file, evidence / f"{name}.log")
                saved = evidence / f"{name}.json"
                if result_file.is_file():
                    shutil.copyfile(result_file, saved)
                else:
                    saved.unlink(missing_ok=True)
        require(result_file.is_file(), f"SPEC_REPORT: AgNesse 没有报告，退出码 {process.returncode}："
                f"{log_file.read_text(encoding='utf-8', errors='replace')}")
        document = json.loads(result_file.read_text(encoding="utf-8"))
        require(document["schemaVersion"] == 1, "SPEC_REPORT: 不支持的 AgNesse 报告版本")
        return Execution(process.returncode, document["run"])
