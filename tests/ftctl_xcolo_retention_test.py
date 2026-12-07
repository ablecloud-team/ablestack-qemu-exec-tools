# SPDX-License-Identifier: Apache-2.0
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib/ftctl"))
import xcolo_retention as retention


class FailbackRetentionTest(unittest.TestCase):
    def test_expiry_needs_both_age_and_rank_and_never_reclaims_pins(self):
        states = [
            ("latest-1", 35, "archived", False),
            ("latest-2", 36, "archived", False),
            ("latest-3", 37, "archived", False),
            ("expired", 38, "archived", False),
            ("pinned", 39, "archived", True),
            ("partial", 40, "pending", False),
        ]
        now = 100 * retention.DAY
        items = [dict(operation_id=name, completed_at=now-age*retention.DAY, state=state, pinned=pin)
                 for name, age, state, pin in states]
        self.assertEqual(retention.eligible_ids(items, 30, 3, now), {"expired"})
        self.assertEqual(retention.eligible_ids(items, 90, 3, now), set())

    def test_running_vm_reference_blocks_recovery_cleanup(self):
        with TemporaryDirectory() as d:
            image = Path(d) / "old.ftctl-before-failback-00000000"
            image.touch()
            ref = f'<domain><devices><disk><source file="{image}"/></disk></devices></domain>'
            with patch.object(retention.Domain, "virsh", side_effect=["vm", "vm", "vm", ref, ref, ""]), \
                    patch.object(retention.Domain, "qmp", return_value=[]):
                with self.assertRaisesRegex(retention.ReleaseError, "references"):
                    retention.guard([image], [])
            self.assertTrue(image.is_file())

    def test_unknown_peer_state_blocks_first_copy(self):
        with TemporaryDirectory() as d:
            image = Path(d) / "old.ftctl-before-failback-00000000"
            image.touch()
            with patch.object(retention.Domain, "virsh", side_effect=retention.ReleaseError("connection failed")):
                with self.assertRaisesRegex(retention.ReleaseError, "connection failed"):
                    retention.guard([image], ["qemu+ssh://192.0.2.1/system"])
            self.assertTrue(image.is_file())

    def test_archive_requires_verified_peer(self):
        with TemporaryDirectory() as d:
            with self.assertRaisesRegex(retention.ReleaseError, "another registered"):
                retention.run(Path(d), "i-2-1-VM", {
                    "source_vm_uuid": "ac8a06c4-e87f-4e83-8d89-0e33709d6e0a", "action": "archive"})
