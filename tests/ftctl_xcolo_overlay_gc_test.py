# SPDX-License-Identifier: Apache-2.0
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib" / "ftctl"))
import xcolo_overlay_gc as gc

VM = "i-2-146-VM"
GENERATION = "protect-i-2-146-VM-20261208190000-abcdef12"
CURRENT = "protect-i-2-146-VM-20261208190100-abcdef34"
LOCAL_HOST, PEER_HOST = "a" * 32, "b" * 32
PRIMARY, STANDBY = "primary-active-sda.qcow2", "secondary-active-sda.qcow2"
HIDDEN = "secondary-hidden-sda.qcow2"


def test_directory(path, create=False):
    if create:
        path.mkdir(parents=True, exist_ok=True)
    gc.require(path.is_dir() and path.resolve(strict=True) == path, "untrusted_directory")


class OverlayCleanupTest(unittest.TestCase):
    def setUp(self):
        self.workspace = tempfile.TemporaryDirectory()
        self.addCleanup(self.workspace.cleanup)
        self.path = Path(self.workspace.name).resolve()
        for name, substitute in (("directory", test_directory), ("host_id", lambda: LOCAL_HOST),
                                 ("trusted_request", lambda path: json.loads(path.read_text()))):
            patcher = patch.object(gc, name, substitute)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.store = gc.Store(self.path / "blockcopy", self.path / "xml", self.path / "state", VM)
        self.folder = self.store.root / GENERATION
        self.folder.mkdir(parents=True)
        self.context = {"generation": GENERATION, "source_uuid": "1" * 32, "standby": "i-2-147-VM",
                        "standby_uuid": "2" * 32, "other_host": PEER_HOST,
                        "peer_uri": "qemu+ssh://192.0.2.7/system", "targets": ["sda"]}

    def content(self, name, size=8192):
        path = self.folder / name
        path.write_bytes(b"X" * size)
        return path

    def own(self, role, *names):
        self.store.begin(self.context, role)
        streams = [self.content(name) for name in names]
        return streams, self.store.claim(GENERATION)

    def test_missing_peer_defers_without_removing_files(self):
        (image,), _ = self.own("primary", PRIMARY)
        self.store.mark(GENERATION, "released")
        with patch.object(gc, "check_references"), patch.object(
                gc.Peer, "call", side_effect=gc.ReleaseError("peer_check_failed")):
            self.assertEqual(gc.reconcile(self.store, "/test/ftctl")[0]["result"], "deferred")
        self.assertTrue(image.exists())
        self.assertFalse(self.store.read(GENERATION)["retired"])

    def test_both_retirement_receipts_are_required_before_deletion(self):
        (image,), _ = self.own("primary", PRIMARY)
        amount = image.stat().st_blocks * 512
        self.store.mark(GENERATION, "superseded")

        def peer(operation, _):
            self.assertTrue(image.exists())
            if operation == "prune":
                self.assertTrue(self.store.read(GENERATION)["retired"])
                return {"files": 2, "reclaimed_bytes": 1024}
            self.assertEqual(operation, "retire")
            return {}

        with patch.object(gc, "check_references"), patch.object(gc.Peer, "call", side_effect=peer) as remote:
            result = gc.reconcile(self.store, "/test/ftctl")
            self.assertEqual(result[0]["primary"], dict(files=1, reclaimed_bytes=amount))
            self.assertEqual(gc.reconcile(self.store, "/test/ftctl"), [])
        self.assertEqual([call.args[0] for call in remote.call_args_list], ["retire", "prune"])
        self.assertFalse(image.exists())
        self.assertTrue(self.store.read(GENERATION)["pair_completed"])
        with self.assertRaisesRegex(gc.ReleaseError, "generation_not_reusable"):
            self.store.begin(self.context, "primary")

    def test_active_and_recovery_candidates_are_held(self):
        (image,), record = self.own("primary", PRIMARY)
        self.store.state.mkdir()
        state = self.store.state / (VM + ".state")
        state.write_text("xcolo_overlay_generation=" + GENERATION + "\n")
        with self.assertRaisesRegex(gc.ReleaseError, "generation_still_needed"):
            self.store.retire(record)
        state.write_text("xcolo_overlay_generation=" + CURRENT + "\n")
        snapshots = self.path / "planned-snapshots"
        snapshots.mkdir()
        (snapshots / "pending.json").write_text(json.dumps({"backing": str(image)}))
        with patch.object(gc, "guard_storage_references"):
            with self.assertRaisesRegex(gc.ReleaseError, "referenced_by_recovery_metadata"):
                self.store.retire(record)
        self.assertTrue(image.exists())

    def test_existing_open_overlay_is_held(self):
        (image,), record = self.own("primary", PRIMARY)
        with image.open("rb"), patch("xcolo_retention.Domain") as domain:
            domain.return_value.virsh.return_value = ""
            with self.assertRaisesRegex(gc.ReleaseError, "recovery disk open"):
                self.store.retire(record)
        self.assertTrue(image.exists())

    def test_replaced_or_linked_image_is_held(self):
        (image,), record = self.own("primary", PRIMARY)
        replacement = self.content("replacement")
        replacement.replace(image)
        with patch.object(gc, "check_references"):
            with self.assertRaisesRegex(gc.ReleaseError, "overlay_identity_changed"):
                self.store.retire(record)
        os.link(image, self.folder / "another-link")
        with self.assertRaisesRegex(gc.ReleaseError, "untrusted_overlay"):
            self.store.retire(record)

    def test_interrupted_unlink_has_idempotent_accounting(self):
        images, record = self.own("secondary", STANDBY, HIDDEN)
        expected = sum(path.stat().st_blocks * 512 for path in images)
        unlink = os.unlink

        def stop_after_first(name, *args, **kwargs):
            if name == HIDDEN and kwargs.get("dir_fd") is not None:
                raise OSError("interrupted during deletion")
            return unlink(name, *args, **kwargs)

        with patch.object(gc, "check_references"):
            self.store.retire(record)
            with patch.object(gc.os, "unlink", side_effect=stop_after_first):
                with self.assertRaisesRegex(OSError, "interrupted"):
                    self.store.prune(record)
            self.assertFalse(images[0].exists())
            self.assertTrue(images[1].exists())
            receipt = self.store.prune(self.store.read(GENERATION))
            self.assertEqual(receipt, dict(files=2, reclaimed_bytes=expected))
            self.assertEqual(self.store.prune(self.store.read(GENERATION)), receipt)

    def test_exposed_failed_generation_needs_positive_write_evidence(self):
        self.own("primary", PRIMARY)
        self.store.mark(GENERATION, "exposed")
        self.store.mark(GENERATION, "unused_rollback")
        self.assertIsNone(self.store.read(GENERATION)["terminal"])
        self.store.mark(GENERATION, "released")
        self.assertEqual(self.store.read(GENERATION)["terminal"], "released")

    def test_legacy_and_other_names_are_never_automatically_retired(self):
        image = self.content(PRIMARY)
        unrelated = self.content("volume.qcow2")
        self.assertFalse(self.store.inventory()[0]["owned"])
        self.assertEqual(gc.reconcile(self.store, "/test/ftctl"), [])
        with self.assertRaisesRegex(gc.ReleaseError, "invalid_generation"):
            self.store.read("../outside")
        self.assertTrue(image.exists() and unrelated.exists())


if __name__ == "__main__":
    unittest.main()
