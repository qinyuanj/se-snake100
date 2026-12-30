from datetime import datetime, timedelta, timezone
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import unittest


class DeviceGate(unittest.TestCase):
    def setUp(self):
        Path("tmp").mkdir(exist_ok=True)
        sandbox = tempfile.TemporaryDirectory(dir="tmp")
        self.addCleanup(sandbox.cleanup)
        self.root = Path(sandbox.name)
        for name in ("client/main.lua", "server/main.lua", "server/_trigger/test.lua", "data/model.lua",
                     "tools/smoke.lua", "tools/device_lane.lua", "tools/device_receipt.lua",
                     "tools/playtest_pointer.lua", "tools/deploy.lua", "tools/editor.lua",
                     "common/arena_rules/formulas.lua"):
            path = self.root / name
            path.parent.mkdir(exist_ok=True, parents=True)
            path.write_text("return 1")
        environment = {"map_id": "map", "sdk_version": "sdk", "editor_cli": "cli", "viewport": "4:3/1185x889"}
        script = """
local json, device = require("dkjson"), require("tools.device_receipt")
local input = json.decode(io.read("a"))
local options = assert(require("tools.smoke").parse_args({"--tier","quick","--expect-mode","prod","--release-check"}))
local content = device.content(input.root, options, input.environment)
local summary = {errorCount=0, warningCount=0}
local raw = json.encode({
  schema="se-snake100.smoke-report/v1", status="passed", ok=true, passed=1, failed=0, tier="quick",
  mode={server_gm_enabled=false, client_gm_enabled=false}, summary=summary, editor_verified=true,
  purpose="acceptance", previous_session="old", play_session="new", final_session="new",
  content_digest=content.digest, probe=content.probe, map_id="map", editor_cli="cli", sdk_version="sdk",
  viewport="4:3/1185x889", goods={ok=true,total=1}, prod_boundary={ok=true},
  trace={playSession="new",windowComplete=true,freshness={hasRunBegin=true},summary=summary}
})
io.write(json.encode({receipt=device.issue(content, raw),report=raw}))
"""
        payload = json.dumps({"root": self.root.as_posix(), "environment": environment})
        pair = json.loads(subprocess.check_output(["lua", "-e", script], input=payload.encode()))
        self.receipt = pair["receipt"].encode()
        self.report = pair["report"].encode()
        digest = hashlib.sha256(self.receipt).hexdigest()
        self.pr = {"number": 42, "user": {"id": 71}}
        self.policy = {"issue": 8, "environment": environment, "reviewers": {"72": ["quick"]},
                       "active": {"42": {"quick": {"comment": 93, "receipt_sha256": digest}}}}
        self.review = {"repository": "test/demo", "pr": 42, "tier": "quick", "decision": "approve",
                       "sessions": ["new"], "receipt_sha256": digest}
        self.comment = {"id": 93, "issue_url": "https://api.github.com/repos/test/demo/issues/8",
                        "user": {"id": 72, "type": "User"}, "created_at": datetime.now(timezone.utc).isoformat()}
        self.comment["updated_at"] = self.comment["created_at"]
        self.branch = {"name": "device-reviews", "protected": True, "commit": {"sha": "a" * 40}}

    def read(self, route):
        return {
            "branches/device-reviews": json.dumps(self.branch).encode(),
            "issues/8": b'{"state":"open"}',
            "issues/comments/93": json.dumps({**self.comment, "body": json.dumps(self.review)}).encode(),
            "contents/policy.json?ref=" + "a" * 40: json.dumps(self.policy).encode(),
            "contents/42/quick/receipt.json?ref=" + "a" * 40: self.receipt,
            "contents/42/quick/report.json?ref=" + "a" * 40: self.report,
        }[route]

    def verify(self):
        from tools.verification_device import verify_devices
        verify_devices(self.root, ["quick"], "test/demo", self.pr, self.read)

    def test_only_independent_active_scoped_review_can_be_used(self):
        self.verify()
        for target, field, invalid in (
            (self.branch, "protected", False), (self.branch, "name", "feature"),
            (self.comment, "updated_at", "2020-01-01T00:00:00Z"),
            (self.pr["user"], "id", 72), (self.comment["user"], "id", 73),
            (self.comment["user"], "type", "Bot"), (self.comment, "id", 94),
            (self.comment, "issue_url", "https://api.github.com/repos/test/demo/issues/42"),
            (self.comment, "created_at", (datetime.now(timezone.utc) - timedelta(days=8)).isoformat()),
            (self.review, "tier", "pointer"), (self.review, "pr", 4), (self.review, "decision", "revoke"),
            (self.review, "repository", "other/demo"), (self.review, "sessions", ["old"]),
            (self.review, "receipt_sha256", "0" * 64), (self.policy, "reviewers", {"72": ["core"]}),
            (self.policy, "active", {}), (self.policy["environment"], "map_id", "other"),
        ):
            original = target[field]
            target[field] = invalid
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.verify()
            target[field] = original

    def test_revocation_during_verification_invalidates_snapshot(self):
        from tools.verification_device import verify_devices

        def revoke(route):
            if "report.json" in route:
                self.branch["commit"]["sha"] = "b" * 40
            return self.read(route)

        with self.assertRaisesRegex(ValueError, "复核分支已变化"):
            verify_devices(self.root, ["quick"], "test/demo", self.pr, revoke)

    def test_missing_or_stale_bytes_cannot_be_replaced_by_pr_files(self):
        (self.root / "policy.json").write_text(json.dumps(self.policy))
        (self.root / "receipt.json").write_bytes(self.receipt)
        receipt, self.receipt = self.receipt, b""
        with self.assertRaises(ValueError):
            self.verify()
        self.receipt = receipt
        self.report += b" "
        with self.assertRaises(ValueError):
            self.verify()
        self.report = self.report[:-1]
        (self.root / "client/main.lua").write_text("return 2")
        with self.assertRaises(ValueError):
            self.verify()

    def test_candidate_code_and_symlinks_are_never_trusted(self):
        verifier = self.root / "tools/device_receipt.lua"
        verifier.write_text("error('executed candidate verifier')")
        with self.assertRaisesRegex(ValueError, "内容闭包") as caught:
            self.verify()
        self.assertNotIn("executed candidate verifier", str(caught.exception))
        verifier.write_text("return 1")
        link = self.root / "client/alias.lua"
        try:
            link.symlink_to(self.root / "client/main.lua")
        except OSError:
            from unittest.mock import patch
            with patch("os.path.islink", side_effect=lambda p: Path(p) == link), self.assertRaises(ValueError):
                link.write_text("return 1")
                self.verify()
        else:
            with self.assertRaises(ValueError):
                self.verify()
