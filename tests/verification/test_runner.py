from dataclasses import replace
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

from tools.verification_runner import Check, execute, inventory


class Reuse(unittest.TestCase):
    def setUp(self):
        Path("tmp").mkdir(exist_ok=True)
        sandbox = tempfile.TemporaryDirectory(dir="tmp")
        self.addCleanup(sandbox.cleanup)
        self.root = Path(sandbox.name)
        self.source = self.root / "nested.lua"
        self.source.write_text("return 1")
        self.check = Check("fixed", "L2", (sys.executable, "-c",
            "print('{\"executed\":1,\"assertions\":2,\"failure_id\":false}')"), (self.source,))

    def hit(self, check=None, **options):
        return execute([check or self.check], self.root, **options)[0]["cached"]

    def test_index_keys_follow_the_input_closure(self):
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(self.root)
        subprocess.run(["git", "init", "-q"], check=True)
        check = replace(self.check, inputs=(Path("nested.lua"),))

        def run():
            files = inventory(time.monotonic() + 10)
            return execute([check], Path(".git/results"), files=files)[0]["cached"]

        self.assertFalse(run())
        Path("notes.md").write_text("irrelevant")
        subprocess.run(["git", "add", "notes.md"], check=True)
        self.assertTrue(run())
        subprocess.run(["git", "add", "nested.lua"], check=True)
        self.assertFalse(run())

    def test_index_only_drift_rejects_even_when_worktree_bytes_match(self):
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(self.root)
        subprocess.run(["git", "init", "-q"], check=True)
        subprocess.run(["git", "add", "nested.lua"], check=True)
        files = inventory(time.monotonic() + 10)
        command = ("import subprocess; subprocess.run(['git','update-index','--chmod=+x','nested.lua'],check=True);"
                   + self.check.command[2])
        check = replace(self.check, command=(sys.executable, "-c", command), inputs=(Path("nested.lua"),))
        with self.assertRaisesRegex(ValueError, "漂移"):
            execute([check], Path(".git/results"), files=files)

    def test_only_same_command_protocol_inputs_and_owner_can_hit(self):
        self.assertFalse(self.hit())
        self.assertTrue(self.hit())
        self.assertFalse(self.hit(no_cache=True))
        self.source.write_text("return 2")
        self.assertFalse(self.hit())
        renamed = self.root / "renamed.lua"
        renamed.write_text("return 2")
        self.assertFalse(self.hit(replace(self.check, inputs=(renamed,))))
        changed = replace(self.check, command=(*self.check.command, "--domain", "new"))
        self.assertFalse(self.hit(changed))
        self.assertTrue(self.hit(changed))
        self.assertFalse(self.hit(changed, versions="bridge-v2"))
        with self.assertRaises(ValueError):
            self.hit(replace(self.check, layer="L1"))

    def test_cold_normal_normal_sequence_is_not_cached_then_cached(self):
        outcomes = [self.hit(no_cache=True), self.hit(), self.hit()]
        self.assertEqual(outcomes, [False, False, True])

    def test_receipt_requires_all_planned_cases_even_on_success_exit(self):
        for check in (self.check, replace(self.check, id="agnesse", command=(
                sys.executable, "-X", "utf8", "-c", "print('AgNesse 业务规格：1 页通过，3 个断言（不计入 Lua 用例）')"))):
            self.assertFalse(self.hit(check))
            self.assertTrue(self.hit(check))
            with self.assertRaisesRegex(ValueError, "证据"):
                self.hit(replace(check, cases=2))
            self.assertFalse(self.hit(check))

    def test_uncertain_missing_failed_drift_and_timeout_revoke_success(self):
        self.assertFalse(self.hit())
        self.assertFalse(self.hit(replace(self.check, uncertain=True)))
        self.assertFalse(self.hit())
        self.source.unlink()
        with self.assertRaises(FileNotFoundError):
            self.hit()
        self.source.write_text("return 1")
        self.assertFalse(self.hit())
        for code, message in (("raise SystemExit(3)", "退出码"),
                              ("print('{}')", "证据"),
                              ("import time;time.sleep(4)", "超时"),
                              (f"open({str(self.source)!r},'w').write('return 3');" + self.check.command[2], "漂移")):
            broken = replace(self.check, command=(sys.executable, "-c", code))
            with self.assertRaisesRegex(ValueError, message):
                self.hit(broken, timeout=.2 if "sleep" in code else 10, no_cache=True)
            self.source.write_text("return 1")
            self.assertFalse(self.hit())
        with self.assertRaises(ValueError):
            execute([], self.root)
