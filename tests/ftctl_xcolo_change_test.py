# SPDX-License-Identifier: Apache-2.0
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib" / "ftctl"))
import xcolo_change as change
from xcolo_release import ReleaseError


class FtChangeTest(unittest.TestCase):
    def setUp(self):
        work = TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.path = Path(work.name) / "plan.json"
        self.args = SimpleNamespace(action="begin", request="trusted.json", plan=self.path)
        self.primary = Mock()
        self.primary.name = "i-2-100-VM"
        self.secondary = Mock()
        self.request = {
            "operation_id": "82958527-d52c-4005-8a78-35621b02cc9a",
            "operation": "snapshot",
            "generation": "protect-i-2-100-VM-first",
            "source_host_uuid": "a4af394f-a045-49cc-9f4c-cbf877fe5244",
            "source_vm_uuid": "034b3d46-38e9-4694-8812-33a1d40a8c91",
            "target_host_uuid": "22867544-8368-4a91-b8b2-16ce0b65980c",
            "target_vm_uuid": "72958527-d52c-4005-8a78-35621b02cc92",
        }
        stubs = patch.multiple(change, trusted_request=Mock(return_value=self.request),
                               host_uuid=Mock(side_effect=lambda domain: "primary" if domain is self.primary else "peer"),
                               process_identity=Mock(return_value={"pid": 8, "start": "1", "boot": "a"}),
                               verify_pair=Mock(return_value=["sda"]),
                               verify_standalone=Mock(return_value=["sda"]))
        stubs.start()
        self.addCleanup(stubs.stop)

    def perform(self, action):
        self.args.action = action
        return change.run(self.args, self.primary, self.secondary)

    def test_retries_and_changed_generation_after_observed_standalone(self):
        self.assertEqual(self.perform("begin")["phase"], "prepared")
        self.assertEqual(self.perform("begin"), self.perform("status"))
        self.assertEqual(self.perform("standalone")["phase"], "standalone")
        self.request["replacement_generation"] = self.request["generation"]
        with self.assertRaisesRegex(ReleaseError, "replacement generation"):
            self.perform("complete")
        self.request["replacement_generation"] = "protect-i-2-100-VM-next"
        self.assertEqual(self.perform("complete")["phase"], "completed")
        self.assertEqual(self.perform("complete"), self.perform("status"))

    def test_failed_verification_preserves_operation(self):
        self.perform("begin")
        change.verify_standalone.side_effect = ReleaseError("peer still running")
        with self.assertRaisesRegex(ReleaseError, "peer still running"):
            self.perform("standalone")
        self.assertEqual(json.loads(self.path.read_text())["phase"], "prepared")
        self.request["generation"] = "protect-i-2-100-VM-stale"
        with self.assertRaisesRegex(ReleaseError, "owns this VM"):
            self.perform("begin")

    def test_abort_cannot_clear_standalone_evidence(self):
        self.perform("begin")
        self.perform("standalone")
        with self.assertRaisesRegex(ReleaseError, "cannot relinquish"):
            self.perform("abort")
        self.assertEqual(self.perform("status")["phase"], "standalone")

    def test_existing_qemu_block_job_is_not_changed(self):
        self.primary.qmp.return_value = [{"id": "other-block-job"}]
        with self.assertRaisesRegex(ReleaseError, "block or migration job"):
            change.require_idle(self.primary)
        self.primary.qmp.assert_called_once_with("query-block-jobs")

    def test_new_uuid_cannot_replace_pending_operation(self):
        self.perform("begin")
        self.request["operation_id"] = "a6e79798-56a2-45d7-8537-6ae580f07aa5"
        with self.assertRaisesRegex(ReleaseError, "owns this VM"):
            self.perform("begin")


if __name__ == "__main__":
    unittest.main()
