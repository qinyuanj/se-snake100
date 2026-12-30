from dataclasses import replace
from pathlib import Path
import sys
import tempfile
import unittest

from tools.verification_runner import Check, execute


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
