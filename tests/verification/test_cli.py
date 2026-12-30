import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


def cli(*args):
    return subprocess.run([sys.executable, "tools/verify.py", *args], capture_output=True,
                          env={**os.environ, "JAVA_HOME": "missing-java", "PYTHONUTF8": "1"},
                          encoding="utf-8", timeout=45)


class Plan(unittest.TestCase):
    def test_staged_profile_rejects_unstaged_tracked_and_untracked_changes(self):
        Path("tmp").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir="tmp") as folder:
            root = Path(folder).resolve()
            env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
            env.update(GIT_AUTHOR_NAME="se-test", GIT_AUTHOR_EMAIL="se-test@example.com",
                       GIT_COMMITTER_NAME="se-test", GIT_COMMITTER_EMAIL="se-test@example.com",
                       GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="core.autocrlf", GIT_CONFIG_VALUE_0="false")
            subprocess.run(["git", "init", "-q", root], env=env, check=True)
            for name in ("tools", "tests/native", "specs", "common", "client", "server", "data"):
                shutil.copytree(name, root / name)
            docs = root / "docs"
            docs.mkdir()
            target = docs / "dst.md"
            target.write_text("# DST\n", encoding="utf-8")
            subprocess.run(["git", "add", "-A"], cwd=root, env=env, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "seed"], cwd=root, env=env, check=True)

            def plan_staged():
                return subprocess.run([sys.executable, str(root / "tools/verify.py"), "plan", "--staged"],
                                      cwd=root, env=env, capture_output=True, encoding="utf-8", timeout=45)

            target.write_text("# DST changed\n", encoding="utf-8")
            unstaged = plan_staged()
            self.assertNotEqual(unstaged.returncode, 0)
            self.assertIn("工作树与暂存区不一致", unstaged.stderr)

            target.write_text("# DST\n", encoding="utf-8")
            (docs / "new.md").write_text("# new\n", encoding="utf-8")
            untracked = plan_staged()
            self.assertNotEqual(untracked.returncode, 0)
            self.assertIn("工作树与暂存区不一致", untracked.stderr)

            (docs / "new.md").unlink()
            target.write_text("# DST staged\n", encoding="utf-8")
            subprocess.run(["git", "add", "docs/dst.md"], cwd=root, env=env, check=True)
            clean = plan_staged()
            self.assertEqual(clean.returncode, 0, clean.stderr)
            self.assertEqual(json.loads(clean.stdout)["plan"]["paths"], ["docs/dst.md"])

    def test_truncated_nul_list_cannot_narrow_the_plan(self):
        Path("tmp").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir="tmp") as folder:
            path = Path(folder) / "changes"
            path.write_bytes(b"docs/dst.md")
            self.assertNotEqual(cli("plan", "--files-nul", str(path)).returncode, 0)
            path.write_bytes(b"docs/dst.md\0server/gate/purchase.lua\0")
            result = cli("plan", "--files-nul", str(path))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout)["plan"]["domain"], "full")

    def test_generator_exit_zero_with_empty_plan_is_not_success(self):
        Path("tmp").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir="tmp") as folder:
            tools = Path(folder) / "tools"
            tools.mkdir()
            for name in ("verify.py", "verification_runner.py"):
                shutil.copy(Path("tools") / name, tools)
            (tools / "verification.lua").write_text("io.write('{}')")
            result = subprocess.run([sys.executable, "tools/verify.py", "plan", "--path", "docs/dst.md"],
                                    cwd=folder, capture_output=True)
            self.assertNotEqual(result.returncode, 0)

    def test_isolated_hook_invokes_staged_profile_and_propagates_failure(self):
        Path("tmp").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir="tmp") as folder:
            root = Path(folder).resolve()
            env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
            env.update(GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="core.hooksPath",
                       GIT_CONFIG_VALUE_0=str(root / ".git/hooks"))
            subprocess.run(["git", "init", "-q", root], env=env, check=True)
            for _ in range(2):
                subprocess.run(["lua", "tools/cli.lua", "git-hook-init", "--root", root],
                               env=env, check=True, capture_output=True)
            (root / "tools").mkdir()
            (root / "tools/verify.py").write_text(
                "import sys\nsys.exit(7 if sys.argv[1:] == ['precommit', '--staged'] else 8)\n")
            result = subprocess.run(["git", "hook", "run", "pre-commit"], cwd=root, env=env, capture_output=True)
            self.assertEqual(result.returncode, 7, result.stderr)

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
