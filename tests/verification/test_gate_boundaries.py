import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest


def plan(*paths):
    command = [sys.executable, "tools/verify.py", "plan", "--path", *paths]
    return json.loads(subprocess.check_output(command))


class TrustedEntries(unittest.TestCase):
    def test_every_trusted_executor_must_match_byte_for_byte(self):
        from tools.verification_gate import TRUSTED_ENTRIES, verify_trusted_entries
        required = {
            ".github/workflows/test.yml", ".github/actions/verify-lane/action.yml",
            "tools/verification_gate.py", "tools/verify_ci.py", "tools/verification_runner.py",
            "tools/verify.py", "tools/verification.lua", "tools/ci_scope.lua",
            "tools/agnesse/run.py", "tools/agnesse/results.py", "tools/agnesse/suite.py",
            "tools/agnesse/scenarios.py", "tools/dst.lua",
        }
        self.assertLessEqual(required, set(TRUSTED_ENTRIES))
        workflow = Path(".github/workflows/test.yml").read_text(encoding="utf-8")
        block = workflow.split("$trustedPaths = @(", 1)[1].split(")", 1)[0]
        self.assertEqual(set(re.findall(r"'([^']+)'", block)), set(TRUSTED_ENTRIES))
        Path("tmp").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir="tmp") as folder:
            candidate = Path(folder)
            for name in TRUSTED_ENTRIES:
                target = candidate / name
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(name, target)
            verify_trusted_entries(candidate, Path("."))
            for name in sorted(required):
                original = (candidate / name).read_bytes()
                (candidate / name).write_bytes(original + b"\n-- tampered\n")
                with self.subTest(path=name), self.assertRaisesRegex(ValueError, "受保护|独立复核|SE_TRUSTED_VERIFIER"):
                    verify_trusted_entries(candidate, Path("."))
                (candidate / name).write_bytes(original)
            (candidate / "tools/verify.py").unlink()
            with self.assertRaisesRegex(ValueError, "受保护|独立复核|SE_TRUSTED_VERIFIER"):
                verify_trusted_entries(candidate, Path("."))


class PerItemEvidence(unittest.TestCase):
    def rows(self, item):
        manifest = Path("specs/agnesse/manifest.json") if item == "agnesse" else Path("specs/dst/manifest.json")
        data = json.loads(manifest.read_bytes())
        entries = data["pages"] if item == "agnesse" else data
        key = "min_assertions" if item == "agnesse" else "assertions"
        items = [{"id": name, "status": "passed", "passed": True, "assertions": entry[key]}
                 for name, entry in sorted(entries.items())]
        return {"id": item, "cases": len(items), "count": sum(row["assertions"] for row in items), "cached": False,
                "items": items}

    def test_gate_checks_each_page_and_seed_against_its_own_floor(self):
        from tools.verification_gate import check_results
        document = plan("server/gate/purchase.lua")
        for item in ("agnesse", "fixed"):
            row = self.rows(item)
            check_results(document, item, [row])
            bad_cases = []
            missing = {**row, "items": row["items"][1:], "count": row["count"] - row["items"][0]["assertions"]}
            bad_cases.append(missing)
            duplicate = {**row, "items": row["items"][:-1] + [row["items"][0]]}
            bad_cases.append(duplicate)
            extra = {**row, "items": row["items"] + [{"id": "extra", "status": "passed", "passed": True,
                                                      "assertions": 1}], "count": row["count"] + 1}
            bad_cases.append(extra)
            failed = {**row, "items": [{**row["items"][0], "status": "failed", "passed": False}] + row["items"][1:]}
            bad_cases.append(failed)
            low = {**row, "items": [{**row["items"][0], "assertions": row["items"][0]["assertions"] - 1}]
                   + row["items"][1:]}
            bad_cases.append(low)
            padded = {**row, "count": row["count"] + row["items"][0]["assertions"]}
            bad_cases.append(padded)
            no_details = {key: value for key, value in row.items() if key != "items"}
            bad_cases.append(no_details)
            for bad in bad_cases:
                with self.subTest(item=item, bad=bad), self.assertRaises(ValueError):
                    check_results(document, item, [bad])

    def test_agnesse_and_fixed_lanes_emit_actual_per_item_details(self):
        from tools.verify_ci import run_lane
        from tools.verification_gate import check_results
        document = plan("server/gate/purchase.lua")
        Path("tmp").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir="tmp") as folder:
            root = Path(folder)
            source = root / "plan.json"
            source.write_text(json.dumps(document))
            for lane in ("agnesse", "fixed"):
                run_lane(lane, "pull_request", ["server/gate/purchase.lua"], "head", source, root / lane)
                report = json.loads((root / lane / "result.json").read_bytes())
                row = report["passed"][lane][0]
                self.assertEqual(len(row["items"]), row["cases"])
                self.assertTrue(all(item["status"] in ("passed", "pass") and item["assertions"] > 0
                                    for item in row["items"]))
                self.assertEqual(row["count"], sum(item["assertions"] for item in row["items"]))
                check_results(document, lane, [row])
