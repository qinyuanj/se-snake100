import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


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
