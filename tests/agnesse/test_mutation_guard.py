from copy import deepcopy
from pathlib import Path
import shutil
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).absolute().parents[2] / "tools/agnesse"))

from mutation import verify_baseline, verify_mutant
from results import Execution, SpecFailure
from scenarios import SCENARIOS
from suite import PAGES, REPO, check, check_page, page_file, verify_business


def execution_for(scenario):
    row = [{"value": value, "status": None} for value in scenario.row[:-1]]
    row.append({"status": "fail", "expected": scenario.row[-1], "actual": scenario.actual,
                "value": None, "row": 1, "error": None})
    counts = {"right": 13, "wrong": 1, "ignored": 0, "exceptions": 0, "tableFailures": 0}
    page = {"path": scenario.page, "status": "fail", "counts": counts,
            "blocks": [{"name": "script", "rows": [{"cells": row}]}]}
    server = {"exceptions": [], "exitCode": 0, "launchFailure": None}
    return Execution(1, {"servers": [server], "pages": [page], "counts": counts}), row[-1]


class MutationGuardTest(unittest.TestCase):
    def setUp(self):
        self.scenario = next(case for case in SCENARIOS if case.id == "ACCOUNT-RETRY-ONCE")
        self.expected = {self.scenario.page: 14}

    def test_precise_business_failure_accepts_mutation_but_rejects_run(self):
        run, _ = execution_for(self.scenario)
        verify_mutant(run, self.expected, self.scenario)
        with self.assertRaisesRegex(SpecFailure, self.scenario.id):
            verify_business(run, self.expected)

    def test_unrelated_failures_are_not_mutation_evidence(self):
        for label, alter in {
            "wrong exit": lambda run, cell: setattr(run, "code", 0),
            "wrong page status": lambda run, cell: run.run["pages"][0].update(status="pass"),
            "wrong cell status": lambda run, cell: cell.update(status="error"),
            "wrong actual": lambda run, cell: cell.update(actual="99"),
            "wrong expected": lambda run, cell: cell.update(expected="99"),
            "missing row": lambda run, cell: run.run["pages"][0]["blocks"].clear(),
            "exception": lambda run, cell: run.run["pages"][0]["counts"].update(exceptions=1),
            "missing assertions": lambda run, cell: run.run["pages"][0]["counts"].update(right=12),
            "no transport": lambda run, cell: run.run["servers"].clear(),
        }.items():
            with self.subTest(label=label):
                run, cell = execution_for(self.scenario)
                alter(run, cell)
                with self.assertRaises(SpecFailure):
                    verify_mutant(run, self.expected, self.scenario)

    def test_ambiguous_row_is_not_a_stable_failure_identifier(self):
        run, _ = execution_for(self.scenario)
        rows = run.run["pages"][0]["blocks"][0]["rows"]
        rows.append(deepcopy(rows[0]))
        with self.assertRaisesRegex(SpecFailure, self.scenario.id):
            verify_mutant(run, self.expected, self.scenario)

    def test_only_the_business_failure_gets_its_stable_identifier(self):
        run, cell = execution_for(self.scenario)
        cell["expected"] = "99"
        with self.assertRaisesRegex(SpecFailure, r"^SPEC_ASSERTION:"):
            verify_business(run, self.expected)
        cell.update(expected=self.scenario.row[-1], status="pass")
        with self.assertRaisesRegex(SpecFailure, r"^SPEC_ASSERTION:"):
            verify_business(run, self.expected)

    def test_clean_critical_cells_are_not_bypassed_on_the_baseline(self):
        run, cell = execution_for(self.scenario)
        with self.assertRaisesRegex(SpecFailure, "MUTATION_BASELINE"):
            verify_baseline(run, self.scenario)
        cell["status"] = "pass"
        with self.assertRaisesRegex(SpecFailure, "MUTATION_BASELINE"):
            verify_baseline(run, self.scenario)
        cell["actual"] = cell["expected"]
        verify_baseline(run, self.scenario)


class ExecutionVerifyGuardTest(unittest.TestCase):
    def report(self):
        counts = {"right": 10, "wrong": 0, "ignored": 0, "exceptions": 0, "tableFailures": 0}
        page = {"path": "ReviveShop.PaidRevive", "status": "pass", "counts": counts, "blocks": []}
        server = {"exceptions": [], "launchFailure": None, "exitCode": 0}
        return Execution(0, {"servers": [server], "pages": [page], "counts": {"right": 10}})

    def test_transport_and_assertion_failures_are_independent_signals(self):
        expected = {"ReviveShop.PaidRevive": 10}
        self.assertEqual(self.report().verify(expected), 10)
        cases = {
            "exceptions only": ("SPEC_TRANSPORT",
                                lambda run: run.run["servers"][0].update(exceptions=["boom"])),
            "launch failure only": ("SPEC_TRANSPORT",
                                    lambda run: run.run["servers"][0].update(launchFailure="launch failed")),
            "ignored assertion": ("SPEC_ASSERTION",
                                  lambda run: run.run["pages"][0]["counts"].update(ignored=1)),
        }
        for label, (code, alter) in cases.items():
            with self.subTest(label=label):
                run = self.report()
                alter(run)
                with self.assertRaisesRegex(SpecFailure, f"^{code}:"):
                    run.verify(expected)


class SuiteGuardTest(unittest.TestCase):
    def test_assertion_floor_requires_a_positive_integer_and_allows_one(self):
        path = page_file(REPO / PAGES, "ReviveShop.StaleRevive")
        entry = {"domain": "paid-revive", "tag": "stale-revive", "min_assertions": 1}
        minimum, _ = check_page(path, entry)
        self.assertEqual(minimum, 1)
        for bad in (0, True):
            with self.subTest(bad=bad), self.assertRaisesRegex(SpecFailure, "SPEC_ASSERTION_FLOOR"):
                check_page(path, dict(entry, min_assertions=bad))

    def test_required_new_domain_row_and_marker_are_independent(self):
        scenario = next(case for case in SCENARIOS if case.id == "STALE-REVIVE-KEEP-REJECTED")
        row = "| " + " | ".join(scenario.row) + " |"
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            shutil.copytree(REPO / PAGES, repo / PAGES)
            page = page_file(repo / PAGES, scenario.page)
            text = page.read_text(encoding="utf-8")
            for removed, replacement in (
                (row, "| check | read; | revive_result | unrelated |"),
                (f"`{scenario.id}`", ""),
            ):
                with self.subTest(removed=removed), self.assertRaisesRegex(SpecFailure, scenario.id):
                    page.write_text(text.replace(removed, replacement, 1), encoding="utf-8")
                    check(repo)
