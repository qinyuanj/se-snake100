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


class DeviceGateTransition(unittest.TestCase):
    def test_mode_defaults_to_enforce_and_warn_is_pr_only(self):
        from tools.verification_gate import device_gate_mode

        self.assertEqual(device_gate_mode("pull_request", {}), "enforce")
        self.assertEqual(device_gate_mode("push", {"SE_DEVICE_GATE_MODE": "enforce"}), "enforce")
        self.assertEqual(device_gate_mode("schedule", {}), "enforce")
        self.assertEqual(device_gate_mode("pull_request", {"SE_DEVICE_GATE_MODE": " warn "}), "warn")
        for event in ("push", "schedule"):
            with self.subTest(event=event), self.assertRaisesRegex(ValueError, "仅允许 pull_request"):
                device_gate_mode(event, {"SE_DEVICE_GATE_MODE": "warn"})
        for invalid in ("off", "skip", "WARN", "true"):
            with self.subTest(invalid=invalid), self.assertRaisesRegex(ValueError, "SE_DEVICE_GATE_MODE"):
                device_gate_mode("pull_request", {"SE_DEVICE_GATE_MODE": invalid})

    def run_main(self, mode, tiers=(), audit_error=None):
        import argparse
        import contextlib
        import io
        import os
        from unittest.mock import patch
        from tools import verification_gate as gate

        Path("tmp").mkdir(exist_ok=True)
        sandbox = tempfile.TemporaryDirectory(dir="tmp")
        self.addCleanup(sandbox.cleanup)
        root = Path(sandbox.name)
        artifacts = root / "artifacts"
        (artifacts / "verify-plan").mkdir(parents=True)
        document = {"plan": {"version": 1, "items": [], "domain": "full", "cold": False, "paths": [],
                             "dst_budget": 64}, "files": {}}
        (artifacts / "verify-plan/plan.json").write_text(json.dumps(document), encoding="utf-8")
        changes = root / "changes.nul"
        changes.write_bytes(b"docs/dst.md\0")
        jobs = root / "jobs.json"
        jobs.write_text("{}", encoding="utf-8")
        summary = root / "summary.md"
        opts = argparse.Namespace(event="pull_request", files_nul=changes, candidate_root=root / "candidate",
                                  artifacts_dir=artifacts, sha="head", jobs_json=jobs, repository="test/demo",
                                  pr_number=42, pr_author_id=71, summary_file=summary)
        called = []

        def verify_devices(*args, **kwargs):
            called.append((args, kwargs))
            return [{"tier": tier} for tier in tiers]

        def fake_audit(*args, **kwargs):
            if audit_error:
                raise ValueError(audit_error)
            return list(tiers)

        output = io.StringIO()
        with patch.dict(os.environ, {"SE_DEVICE_GATE_MODE": mode}, clear=False):
            with patch.object(gate, "parse_args", return_value=opts), \
                 patch("tools.verification_device.sanitize_candidate"), \
                 patch.object(gate, "verify_trusted_entries"), \
                 patch("tools.verify_ci.resolve", return_value=document), \
                 patch.object(gate, "audit", side_effect=fake_audit), \
                 patch.object(gate, "load_reports", return_value={}), \
                 patch("tools.verification_device.verify_devices", side_effect=verify_devices), \
                 contextlib.redirect_stdout(output):
                try:
                    gate.main()
                    error = None
                except (SystemExit, ValueError) as caught:
                    error = str(caught)
        text = summary.read_text(encoding="utf-8") if summary.exists() else ""
        return error, output.getvalue(), text, called

    def test_enforce_calls_device_verification(self):
        error, output, _summary, called = self.run_main("enforce", ("quick", "core"))

        self.assertIsNone(error)
        self.assertEqual(len(called), 1)
        self.assertEqual(called[0][0][1], ["quick", "core"])
        self.assertIn("gate 校验通过", output)

    def test_warn_skips_device_verification_and_marks_summary(self):
        error, output, summary, called = self.run_main("warn", ("quick", "matrix"))

        self.assertIsNone(error)
        self.assertEqual(called, [])
        self.assertIn("SE_DEVICE_GATE_MODE=warn", output)
        self.assertIn("quick", output)
        self.assertIn("matrix", output)
        self.assertNotIn("gate 校验通过", output)
        self.assertIn("实机门禁过渡豁免", summary)
        self.assertIn("quick", summary)
        self.assertIn("matrix", summary)

    def test_warn_cannot_hide_offline_verification_failures(self):
        error, _output, summary, called = self.run_main(
            "warn", ("quick",), audit_error="离线证据核验失败")

        self.assertIn("离线证据核验失败", error)
        self.assertEqual(called, [])
        self.assertNotIn("实机门禁过渡豁免", summary)
