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

    def test_capacity_accounts_for_staging_and_replacement_on_same_device(self):
        with TemporaryDirectory() as d:
            path = Path(d)
            plan = f"sda|{path}/root.qcow2|qcow2|p|q|1073741824\n" \
                   f"sdb|{path}/data.qcow2|qcow2|p|q|1073741824"
            with patch.object(retention, "command", return_value='{"fully-allocated": 100}'):
                with self.assertRaisesRegex(retention.ReleaseError, "standby scratch"):
                    retention.check_capacity(d, plan, "99")
                with patch.object(retention.shutil, "disk_usage") as usage:
                    usage.return_value.free = 399
                    with self.assertRaisesRegex(retention.ReleaseError, "local scratch"):
                        retention.check_capacity(d, plan, "100")
                    usage.return_value.free = 400
                    retention.check_capacity(d, plan, "100")

    def test_probe_does_not_publish_a_copy(self):
        with TemporaryDirectory() as d:
            pool = "f83b5d34-b1fd-4ea0-8ae1-ff09f6c49b1a"
            with patch.object(retention, "archive_root", return_value=Path(d)) as probe:
                result = retention.run(Path(d), "i-2-1-VM", {
                    "source_vm_uuid": "ac8a06c4-e87f-4e83-8d89-0e33709d6e0a",
                    "action": "probe", "archive_pool": pool})
            probe.assert_called_once_with(pool)
            self.assertEqual(result["result"], "ok")
            self.assertGreaterEqual(result["free_bytes"], 0)

    def test_live_capture_reuses_recovery_bytes_when_original_was_written_on_first_attempt(self):
        with TemporaryDirectory() as directory:
            area = Path(directory)
            root = area / "records"
            vm = "i-2-1-VM"
            vm_uuid = "ac8a06c4-e87f-4e83-8d89-0e33709d6e0a"
            xml = area / "original.xml"
            xml.write_text(f"<domain><name>{vm}</name><uuid>{vm_uuid}</uuid></domain>")
            source = area / "original.qcow2"
            source.write_bytes(b"before live transfer")
            plan = f"sda|{source}|qcow2|replica|qcow2|1073741824"
            generation = f"protect-{vm}-original"

            def tool(name, *args, timeout):
                self.assertNotEqual(name, "cp")
                if args[0] == "info":
                    return '{"format":"qcow2","virtual-size":1073741824}'
                if args[0] == "convert":
                    Path(args[-1]).write_bytes(Path(args[-2]).read_bytes())
                return ""

            with patch.object(retention, "command", side_effect=tool) as command:
                operation = retention.capture_live(root, vm, "ftctl-before-failback-LIVE0001", generation, xml, plan)
                source.write_bytes(b"partial live transfer data")
                retry = retention.capture_live(root, vm, "ftctl-before-failback-LIVE0002", generation, xml, plan)
            self.assertEqual(operation, retry)
            self.assertEqual(4, command.call_count)
            row = retention.records(root, vm_uuid)[0]
            self.assertEqual("pending", row["state"])
            self.assertEqual(b"before live transfer", Path(row["disks"]["sda"]["path"]).read_bytes())
            retention.seal(root, operation, generation)
            self.assertEqual("local", retention.records(root, vm_uuid)[0]["state"])

    def test_read_only_inventory_does_not_acquire_the_mutation_lock(self):
        with TemporaryDirectory() as d:
            root = Path(d) / "ledger"
            with patch.object(retention, "ledger_lock", side_effect=AssertionError("unexpected mutation lock")):
                result = retention.run(root, "i-2-1-VM", {
                    "source_vm_uuid": "ac8a06c4-e87f-4e83-8d89-0e33709d6e0a", "action": "list"})
            self.assertEqual([], result["copies"])
            self.assertFalse(root.exists())
