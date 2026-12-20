"""Verify the host tool without a hypervisor. Run from this directory."""
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from uuid import uuid4

import checkpoint


class CheckpointTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        base = Path(tmp.name)
        vm = "i-2-3-VM"
        self.uuid = str(uuid4())
        self.live = 200
        self.profile = base / (vm + ".conf")
        self.policy = base / (vm + ".ms")
        self.policy.write_text("200\n")
        self.profile.write_text('FTCTL_PROFILE_MODE="ft"\nFTCTL_PROFILE_NAME="' +
                                self.uuid + '"\nFTCTL_PROFILE_XCOLO_CHECKPOINT_DELAY="200"\n')
        (base / "locks").mkdir()
        (base / "state").mkdir()
        self.state = base / "state" / (vm + ".state")
        self.state.write_text("active_side=primary\nprotection_state=colo_running\n"
                              "transport_state=mirroring\nfencing_state=clear\n"
                              "xcolo_steady_state_gate=ok\nxcolo_primary_guest_health_gate=ok\n")
        self.argv = ["checkpoint.py", vm, self.uuid, "100"]
        for p in [patch.object(checkpoint, "Path", side_effect=lambda x: base if str(x).startswith(("/etc/", "/run/")) else Path(x)),
                  patch.object(checkpoint.subprocess, "check_output", side_effect=self.virsh),
                  patch.object(sys, "argv", self.argv)]:
            p.start()
            self.addCleanup(p.stop)

    def virsh(self, cmd, **kwargs):
        if cmd[1] == "domuuid":
            return self.uuid
        req = json.loads(cmd[-1])
        if req["execute"] == "migrate-set-parameters":
            self.live = req["arguments"]["x-checkpoint-delay"]
        return json.dumps({"return": {"mode": "primary", "status": "colo",
                                       "x-checkpoint-delay": self.live}})

    def check(self, ms):
        self.assertEqual(self.live, ms)
        self.assertEqual(int(self.policy.read_text()), ms)
        self.assertIn('DELAY="%d"' % ms, self.profile.read_text())

    def test_dry_run_and_apply(self):
        checkpoint.main()
        self.check(200)
        self.argv.append("--apply")
        checkpoint.main()
        self.check(100)

    def test_fence(self):
        self.argv.append("--apply")
        self.state.write_text(self.state.read_text().replace("clear", "vm-fenced"))
        with self.assertRaises(RuntimeError):
            checkpoint.main()
        self.check(200)

    def test_rollback(self):
        self.argv.append("--apply")
        replace = checkpoint.replace
        def fail(path, value):
            if path == self.profile and b'"100"' in value:
                raise OSError("test")
            replace(path, value)
        with patch.object(checkpoint, "replace", side_effect=fail), self.assertRaises(OSError):
            checkpoint.main()
        self.check(200)


if __name__ == "__main__":
    unittest.main()
