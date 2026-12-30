import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


def cli(*args):
    return subprocess.run([sys.executable, "tools/verify.py", *args], capture_output=True,
                          env={**os.environ, "JAVA_HOME": "missing-java", "PYTHONUTF8": "1"},
                          encoding="utf-8", timeout=45)


class Plan(unittest.TestCase):
    def test_edit_does_not_require_java_or_run_deep_checks(self):
        result = cli("edit", "--path", "server/gate/purchase.lua", "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        ids = [item["id"] for item in json.loads(result.stdout)["results"]]
        self.assertIn("tests/native/lint_test.lua", ids)
        self.assertIn("tests/unit/snake/purchase_test.lua", ids)
        self.assertTrue(all(name.startswith(("tests/native/", "tests/unit/snake/")) for name in ids))
        self.assertNotIn("tests/native/shard_runner_test.lua", ids)
        self.assertNotEqual(cli("precommit", "--path", "server/gate/purchase.lua", "--timeout", "0.001").returncode, 0)

    def test_recompute_against_independent_change_set(self):
        args = ("--path", "client/arena_panels/ui_layout.lua")
        result = cli("plan", *args)
        self.assertEqual(result.returncode, 0, result.stderr)
        document = json.loads(result.stdout)
        self.assertEqual(document["plan"]["domain"], "client")
        self.assertIn("tests/unit/snake/hud_panel_test.lua", document["files"]["unit"])
        Path("tmp").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir="tmp") as folder:
            path = Path(folder) / "plan.json"
            path.write_text(result.stdout, encoding="utf-8")
            self.assertEqual(cli("plan", *args, "--check-plan", str(path)).returncode, 0)
            del document["files"]["unit"]
            path.write_text(json.dumps(document), encoding="utf-8")
            self.assertNotEqual(cli("plan", *args, "--check-plan", str(path)).returncode, 0)
            self.assertNotEqual(cli("plan", "--files-nul", str(path) + ".missing").returncode, 0)
