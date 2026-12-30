from copy import deepcopy
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

from tools.verification_runner import digest


def plan(*paths, event="pull_request"):
    command = [sys.executable, "tools/verify.py", "plan", "--event", event]
    for path in paths:
        command.extend(["--path", path])
    return json.loads(subprocess.check_output(command))


class Gate(unittest.TestCase):
    def test_stage_recomputes_plan_and_checks_fixed_counts(self):
        from tools.verify_ci import run_lane
        from tools.verification_gate import check_results
        document = plan("server/gate/purchase.lua")
        Path("tmp").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir="tmp") as folder:
            root = Path(folder)
            source = root / "plan.json"
            source.write_text(json.dumps(document))
            run_lane("fixed", "pull_request", ["server/gate/purchase.lua"], "head", source, root)
            report = json.loads((root / "result.json").read_bytes())
            results = report["passed"]["fixed"]
            self.assertEqual((results[0]["count"], results[0]["cases"]), (70, 10))
            for item in ("fixed", "agnesse"):
                with self.assertRaises(ValueError):
                    check_results(document, item, [{"id": item, "cases": 1, "count": 1, "cached": False}])
            with self.assertRaises(ValueError):
                run_lane("fixed", "pull_request", ["README.md"], "head", source, root)
            self.assertFalse((root / "result.json").exists())

    def test_docs_require_static_evidence_and_explicit_skips(self):
        from tools.verification_gate import audit
        document = plan("docs/dst.md")
        jobs = dict.fromkeys(("plan", "fast", "deep"), "success")
        reports = {}
        for lane in ("static", "unit", "agnesse", "fixed", "special", "deep"):
            reports[lane] = {"lane": lane, "sha": "head", "plan_digest": digest(document), "passed": {}}
        reports["static"]["passed"]["static"] = [
            {"id": name, "cached": False, "count": 1} for name in (
                "tests/native/lint_test.lua", "tests/native/repo_contracts_test.lua",
                "tests/native/ui_contract_guard_test.lua", "emmy")]
        self.assertEqual(audit(document, reports, jobs, "head"), [])
        for job in jobs:
            for result in ("skipped", "cancelled", "timed_out", "failure", ""):
                with self.subTest(job=job, result=result), self.assertRaises(ValueError):
                    audit(document, reports, {**jobs, job: result}, "head")
        for change in ({"count": 0}, {"count": True}, {"cached": True}, {"id": "emmy"}):
            bad = deepcopy(reports)
            bad["static"]["passed"]["static"][0].update(change)
            with self.assertRaises(ValueError):
                audit(document, bad, jobs, "head")
        for change in ({"plan_digest": "stale"}, {"sha": "previous"}, {"passed": {}}):
            bad = deepcopy(reports)
            bad["static"].update(change)
            with self.assertRaises(ValueError):
                audit(document, bad, jobs, "head")
        reports["fixed"]["passed"]["fixed"] = []
        with self.assertRaises(ValueError):
            audit(document, reports, jobs, "head")


class TrustedPlan(unittest.TestCase):
    def test_policy_reads_candidate_without_loading_candidate_modules(self):
        Path("tmp").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir="tmp") as folder:
            root = Path(folder)
            for name in ("tests", "common", "client", "server", "specs", "tools"):
                shutil.copytree(name, root / name)
            (root / "tools/verification.lua").write_text("error('candidate executed')")
            (root / "tests/integration/extra_test.lua").write_text("error('not a plan input script')")
            result = subprocess.run(["lua", "tools/verification.lua"], input=json.dumps({
                "root": root.as_posix(), "paths": [], "event": "push",
            }), capture_output=True, encoding="utf-8", check=True)
            files = json.loads(result.stdout)["files"]
            self.assertIn("tests/integration/extra_test.lua", list(files["integration"]))
