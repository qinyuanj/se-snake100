from copy import deepcopy
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest

from tools.verification_runner import digest


def plan(*paths, event="pull_request"):
    command = [sys.executable, "tools/verify.py", "plan", "--event", event]
    for path in paths:
        command.extend(["--path", path])
    return json.loads(subprocess.check_output(command))


class Gate(unittest.TestCase):
    def test_migrated_assertions_cannot_shrink_even_with_all_cases_present(self):
        from tools.verification_gate import check_results
        document = plan("server/gate/purchase.lua")
        for item, cases, minimum in (("agnesse", 6, 89), ("fixed", 10, 70)):
            path = Path("specs", "agnesse" if item == "agnesse" else "dst", "manifest.json")
            manifest = json.loads(path.read_bytes())
            entries = manifest["pages"] if item == "agnesse" else manifest
            key = "min_assertions" if item == "agnesse" else "assertions"
            items = [{"id": name, "status": "passed", "passed": True, "assertions": entry[key]}
                     for name, entry in sorted(entries.items())]
            row = {"id": item, "cases": cases, "count": minimum, "cached": False, "items": items}
            check_results(document, item, [row])
            with self.subTest(item=item), self.assertRaisesRegex(ValueError, "断言"):
                check_results(document, item, [{**row, "count": minimum - 1}])
            Path("tmp").mkdir(exist_ok=True)
            with tempfile.TemporaryDirectory(dir="tmp") as folder:
                root = Path(folder)
                path = Path("specs", "agnesse" if item == "agnesse" else "dst", "manifest.json")
                manifest = json.loads(path.read_bytes())
                entries = manifest["pages"] if item == "agnesse" else manifest
                key = "min_assertions" if item == "agnesse" else "assertions"
                first, second, *_ = entries.values()
                first[key] -= 1
                second[key] += 1
                (root / path).parent.mkdir(parents=True)
                (root / path).write_text(json.dumps(manifest))
                with self.subTest(item=item), self.assertRaisesRegex(ValueError, "断言"):
                    check_results(document, item, [row], root)

    def test_deep_and_special_lanes_cannot_substitute_other_successes(self):
        from tools.verification_gate import check_results, targets
        document = plan(event="schedule")
        load = "tests/integration/performance_test.lua"
        self.assertEqual(targets(document, "load"), {load})
        self.assertEqual(targets(document, "integration") | {load}, set(document["files"]["integration"]))
        self.assertNotIn(load, targets(document, "integration"))
        transport = targets(document, "transport")
        self.assertIn("tests/native/slow", " ".join(transport))
        self.assertTrue({"tests/verification", "tests/agnesse", "capabilities"} <= transport)
        with self.assertRaises(ValueError):
            targets(document, "tla")
        from tools.verify_ci import mutation_results
        with self.assertRaises(ValueError):
            check_results(document, "mutation", mutation_results(
                "AgNesse 定向变异已捕获 ACCOUNT-RETRY-ONCE：预期 1，实际 2\nSlim 断开"))

    def test_exploration_evidence_requires_every_sample_and_assertion(self):
        from tools.verification_gate import check_results
        from tools.verify_ci import explore
        document = plan("server/gate/persistence.lua")
        Path("tmp").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir="tmp") as folder:
            results = explore(document, Path(folder))
            check_results(document, "dst", results)
            self.assertEqual(results[0]["executed"], 64)
            self.assertGreaterEqual(results[0]["count"], 64)
            with self.assertRaises(ValueError):
                check_results(plan(event="schedule"), "dst", results)
            for invalid in ({"count": 0}, {"executed": 63}, {"failure_id": "expect:once:SIZE"},
                            {"seeds": []}, {"error": "bridge interrupted"}):
                with self.assertRaises(ValueError):
                    check_results(document, "dst", [{**results[0], **invalid}])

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
        jobs = {"plan": "success", "unit": "skipped", "agnesse": "skipped",
                "fixed": "skipped", "special": "skipped", "deep": "skipped"}
        reports = {"static": {"lane": "static", "sha": "head", "plan_digest": digest(document), "passed": {
            "static": [{"id": name, "cached": False, "count": 1} for name in (
                "tests/native/lint_test.lua", "tests/native/repo_contracts_test.lua",
                "tests/native/ui_contract_guard_test.lua", "emmy")],
        }}}
        self.assertEqual(audit(document, reports, jobs, "head"), [])
        for result in ("skipped", "cancelled", "timed_out", "failure", ""):
            with self.subTest(plan=result), self.assertRaises(ValueError):
                audit(document, reports, {**jobs, "plan": result}, "head")
        for job in ("unit", "agnesse", "fixed", "special", "deep"):
            for result in ("success", "cancelled", "timed_out", "failure", ""):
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
        with self.assertRaises(ValueError):
            audit(plan("client/arena_panels/ui_layout.lua"), reports, jobs, "head")
        reports["fixed"] = {"lane": "fixed", "sha": "head", "plan_digest": digest(document),
                            "passed": {"fixed": []}}
        with self.assertRaises(ValueError):
            audit(document, reports, jobs, "head")
        reports["fixed"]["passed"] = {}
        with self.assertRaises(ValueError):
            audit(document, reports, jobs, "head")

    def test_gate_cli_requires_original_plan_and_recomputes_without_importing_candidate(self):
        Path("tmp").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir="tmp") as folder:
            root = Path(folder)
            candidate = root / "candidate"
            (candidate / "tests/native").mkdir(parents=True)
            (candidate / "tools").mkdir()
            from tools.verification_gate import TRUSTED_ENTRIES
            for name in TRUSTED_ENTRIES:
                target = candidate / name
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(name, target)
            document = plan("docs/dst.md")
            for name in document["files"]["static"]:
                shutil.copy(name, candidate / name)
            (root / "changes.nul").write_bytes(b"docs/dst.md\0")
            jobs = dict.fromkeys(("unit", "agnesse", "fixed", "special", "deep"), "skipped")
            (root / "jobs.json").write_text(json.dumps({**jobs, "plan": "success"}))
            stage = root / "verify-plan"
            stage.mkdir()
            results = [{"id": name, "count": 1, "cached": False} for name in (*document["files"]["static"], "emmy")]
            (stage / "result.json").write_text(json.dumps({"lane": "static", "sha": "head",
                "plan_digest": digest(document), "passed": {"static": results}}))

            def gate():
                return subprocess.run([sys.executable, "-m", "tools.verification_gate", "--event", "pull_request",
                    "--files-nul", root / "changes.nul", "--candidate-root", candidate, "--artifacts-dir", root,
                    "--sha", "head", "--jobs-json", root / "jobs.json"], capture_output=True)

            self.assertNotEqual(gate().returncode, 0)
            (stage / "plan.json").write_text(json.dumps(document))
            result = gate()
            self.assertEqual(result.returncode, 0, result.stderr)
            document["plan"]["items"][0]["reason"] = "self-attested"
            (stage / "plan.json").write_text(json.dumps(document))
            self.assertNotEqual(gate().returncode, 0)

    def test_lane_cli_emits_stage_outputs_and_rejects_truncated_changes(self):
        Path("tmp").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir="tmp") as folder:
            root = Path(folder)
            nul_file = root / "changes.nul"
            plan_file = root / "plan.json"
            gh_out = root / "github.out"
            summary = root / "summary.md"
            nul_file.write_bytes(b"server/gate/purchase.lua")
            bad = subprocess.run([
                sys.executable, "-m", "tools.verify_ci", "lane", "--lane", "fixed",
                "--event", "pull_request", "--files-nul", str(nul_file),
                "--sha", "a" * 40, "--plan", str(plan_file), "--output", str(root / "fixed"),
            ], capture_output=True, encoding="utf-8")
            self.assertNotEqual(bad.returncode, 0)
            nul_file.write_bytes(b"server/gate/purchase.lua\0")
            plan_file.write_text(json.dumps(plan("server/gate/purchase.lua")), encoding="utf-8")
            ok = subprocess.run([
                sys.executable, "-m", "tools.verify_ci", "lane", "--lane", "fixed",
                "--event", "pull_request", "--files-nul", str(nul_file),
                "--sha", "a" * 40, "--plan", str(plan_file), "--output", str(root / "fixed"),
                "--github-output", str(gh_out), "--summary-file", str(summary),
            ], capture_output=True, encoding="utf-8")
            self.assertEqual(ok.returncode, 0, ok.stderr)
            lines = dict(line.split("=", 1) for line in gh_out.read_text(encoding="utf-8").splitlines())
            self.assertEqual(lines, {
                "run_unit": "true", "run_agnesse": "true", "run_fixed": "true",
                "run_special": "true", "run_mutation": "true",
                "run_deep": "true", "run_transport": "false",
            })
            self.assertIn("mutation", summary.read_text(encoding="utf-8"))


class TrustedPlan(unittest.TestCase):
    def test_device_gate_mode_is_admin_controlled_pr_only(self):
        workflow = Path(".github/workflows/test.yml").read_text(encoding="utf-8")
        before, gate = workflow.split("\n  gate:\n", 1)
        self.assertNotIn("SE_DEVICE_GATE_MODE", before)
        self.assertEqual(gate.count("SE_DEVICE_GATE_MODE:"), 1)
        self.assertIn(
            "SE_DEVICE_GATE_MODE: ${{ github.event_name == 'pull_request' && vars.SE_DEVICE_GATE_MODE || 'enforce' }}",
            gate)

    def test_gate_job_workflow_binding_and_required_job_statuses_end_to_end(self):
        from tools.verification_gate import LANES, audit, targets
        workflow = Path(".github/workflows/test.yml").read_text(encoding="utf-8")
        gate = workflow.split("\n  gate:\n", 1)[1]
        marker = "      - name: 汇总上游作业真实状态\n"
        step = gate.split(marker, 1)[1].split("\n      - ", 1)[0]
        env_block = step.split("        env:\n", 1)[1].split("        run: |\n", 1)[0]
        mapping = dict(re.findall(r"^\s+(\w+): \$\{\{ needs\.(\w+)\.result \}\}$", env_block, re.M))
        expected_binding = {"PLAN": "plan", "RULES": "rules", "AGNESSE": "agnesse",
                            "FIXED": "fixed", "SPECIAL": "special", "DEEP": "deep"}
        self.assertEqual(mapping, expected_binding)
        script = textwrap.dedent(step.split("        run: |\n", 1)[1])
        document = plan(event="schedule")
        required = {entry["id"] for entry in document["plan"]["items"] if entry["required"]}
        reports = {}
        for lane, items in LANES.items():
            needed = [item for item in items if item in required]
            if not needed:
                continue
            passed = {}
            for item in needed:
                if item == "dst":
                    budget = document["plan"]["dst_budget"]
                    results = [{"id": "specs/exploration/payment-race.json", "cached": False, "count": budget,
                                "budget": budget, "executed": budget, "seeds": ["seed"] * budget, "seed": "seed",
                                "assertions": budget, "failure_id": False}]
                elif item in ("agnesse", "fixed"):
                    path = Path("specs", "agnesse" if item == "agnesse" else "dst", "manifest.json")
                    data = json.loads(path.read_bytes())
                    entries = data["pages"] if item == "agnesse" else data
                    key = "min_assertions" if item == "agnesse" else "assertions"
                    details = [{"id": name, "status": "passed", "passed": True, "assertions": entry[key]}
                               for name, entry in sorted(entries.items())]
                    results = [{"id": item, "cases": len(details),
                                "count": sum(row["assertions"] for row in details), "cached": False, "items": details}]
                else:
                    results = [{"id": name, "cached": False, "count": 1}
                               for name in sorted(targets(document, item))]
                passed[item] = results
            reports[lane] = {"lane": lane, "sha": "head", "plan_digest": digest(document), "passed": passed}

        def run_jobs(statuses, binding=None):
            binding = binding or mapping
            environment = {**os.environ, **{key: statuses[job] for key, job in binding.items()}}
            Path("tmp").mkdir(exist_ok=True)
            with tempfile.TemporaryDirectory(dir="tmp") as folder:
                script_file = Path(folder) / "jobs.ps1"
                script_file.write_text(script, encoding="utf-8")
                subprocess.run(["pwsh", "-NoProfile", "-File", str(script_file)], cwd=folder, env=environment,
                               check=True, capture_output=True)
                return json.loads((Path(folder) / "jobs.json").read_text(encoding="utf-8-sig"))

        success = dict.fromkeys(expected_binding.values(), "success")
        self.assertEqual(audit(document, reports, run_jobs(success), "head"), [])
        job_keys = {"plan": "plan", "rules": "unit", "agnesse": "agnesse", "fixed": "fixed",
                    "special": "special", "deep": "deep"}
        for job in expected_binding.values():
            for result in ("failure", "cancelled", "skipped"):
                statuses = {**success, job: result}
                with self.subTest(job=job, result=result), self.assertRaisesRegex(ValueError, job_keys[job]):
                    audit(document, reports, run_jobs(statuses), "head")
        misbound = {**mapping, "DEEP": "plan"}
        hidden = run_jobs({**success, "deep": "failure"}, binding=misbound)
        self.assertEqual(hidden["deep"], "success")
        self.assertNotEqual(misbound, mapping)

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

    def test_bootstrap_blocks_without_admin_pin_and_never_falls_back_to_pr_code(self):
        workflow = Path(".github/workflows/test.yml").read_text(encoding="utf-8")
        block = workflow.split("id: trusted", 1)[1].split("run: |\n", 1)[1].split("\n      - ", 1)[0]
        resolver = textwrap.dedent(block)
        stub = """
function gh {
    if ($args[1] -ceq 'repos/test/demo/branches/ci-verifier') {
        return $env:BRANCH
    }
    throw 'unexpected branch'
}
"""
        Path("tmp").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir="tmp") as folder:
            script = Path(folder) / "resolver.ps1"
            script.write_text(stub + resolver, encoding="utf-8")
            output = Path(folder) / "github.out"
            audited = "a" * 40
            base = "b" * 40
            pin = f"202:{audited}"
            for value, protected, event, revision, expected in (
                ("", True, "pull_request", audited, base),
                (f"205:{audited}", True, "pull_request", audited, base),
                (pin, True, "pull_request", audited, audited),
                (pin, False, "pull_request", audited, None),
                (f"202:{base}", True, "pull_request", audited, None),
                ("202:" + "c" * 40, True, "pull_request", "c" * 40, None),
                ("202:" + "d" * 40, True, "pull_request", "d" * 40, None),
                ("202:main", True, "pull_request", audited, None),
                ("", True, "workflow_dispatch", audited, None),
            ):
                output.unlink(missing_ok=True)
                env = dict(os.environ, SE_TRUSTED_VERIFIER=value, GITHUB_REPOSITORY="test/demo",
                           GITHUB_OUTPUT=str(output), GITHUB_EVENT_NAME=event, GITHUB_SHA="c" * 40,
                           PR_NUMBER="202", BASE_SHA=base, GITHUB_BASE_REF="main", GITHUB_REF="refs/pull/202/merge",
                           HEAD_SHA="d" * 40, BRANCH=json.dumps({"protected": protected, "commit": {"sha": revision}}))
                result = subprocess.run(["pwsh", "-NoProfile", "-File", script], env=env, capture_output=True)
                with self.subTest(value=value, protected=protected, event=event):
                    if expected:
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(output.read_text().strip(), f"sha={expected}")
                    else:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertFalse(output.exists())
