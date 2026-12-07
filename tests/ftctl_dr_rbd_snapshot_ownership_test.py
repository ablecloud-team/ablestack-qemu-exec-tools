#!/usr/bin/env python3
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements. See the NOTICE file
# distributed with this work for additional information.
import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib" / "ftctl"))
from dr_rbd_snapshot import RbdSnapshot, SnapshotOwnershipError, metadata_key, owner
from dr_user_snapshot import SnapshotDenied, classify


class FakeRbd:
    def __init__(self):
        self.image = "rbd/guest"
        self.image_id = "guest-id"
        self.sequence = 8
        self.snapshots = {}
        self.metadata = {}
        self.destructive = []

    def __call__(self, *args):
        if args[:2] == ("ceph", "fsid"):
            return "ceph-id"
        if args[:2] == ("rbd", "info"):
            return json.dumps({"id": self.image_id})
        if args[:3] == ("rbd", "snap", "ls"):
            return json.dumps(list(self.snapshots.values()))
        if args[:3] == ("rbd", "snap", "create"):
            name = args[3].split("@", 1)[1]
            if name in self.snapshots:
                raise SnapshotOwnershipError("conflicting Ceph snapshot")
            self.sequence += 1
            self.snapshots[name] = dict(name=name, id=self.sequence, protected=False)
            return ""
        if args[:3] == ("rbd", "image-meta", "set"):
            self.metadata[args[4]] = args[5]
            return ""
        if args[:3] == ("rbd", "image-meta", "get"):
            if args[4] not in self.metadata:
                raise SnapshotOwnershipError("missing metadata")
            return self.metadata[args[4]]
        if args[:3] == ("rbd", "image-meta", "remove"):
            self.metadata.pop(args[4])
            return ""
        if args[:3] == ("rbd", "snap", "unprotect"):
            assert args[args.index("--image-id") + 1] == self.image_id
            name = args[args.index("--snap") + 1]
            self.destructive.append(("unprotect", name))
            self.snapshots[name]["protected"] = False
            return ""
        if args[:3] == ("rbd", "snap", "rm"):
            assert args[args.index("--image-id") + 1] == self.image_id
            snapshot_id = int(args[args.index("--snap-id") + 1])
            name = next(name for name, snap in self.snapshots.items() if snap["id"] == snapshot_id)
            self.destructive.append(("rm", name))
            self.snapshots.pop(name)
            return ""
        raise AssertionError(args)


class SnapshotOwnershipTest(unittest.TestCase):
    def setUp(self):
        self.ceph = FakeRbd()
        self.store = RbdSnapshot(self.ceph)
        self.match = owner("plan", "checkpoint-39", "vda", 39, "source")

    def test_names_in_dr_namespace_do_not_make_user_snapshots_owned(self):
        name = "ftctl-dr-987-39"
        self.ceph("rbd", "snap", "create", "rbd/guest@" + name)
        with self.assertRaisesRegex(SnapshotOwnershipError, "OWNERSHIP_UNPROVEN"):
            self.store.create(self.ceph.image, name, self.match)
        with self.assertRaisesRegex(SnapshotOwnershipError, "OWNERSHIP_UNPROVEN"):
            self.store.prune(self.ceph.image, name, self.match)
        self.assertIn(name, self.ceph.snapshots)
        self.assertEqual({}, self.ceph.metadata)
        self.assertEqual([], self.ceph.destructive)

    def test_prunes_exact_record_and_preserves_ordinary_snapshot(self):
        self.ceph("rbd", "snap", "create", "rbd/guest@user-snapshot")
        s = self.store.create(self.ceph.image, "owned", self.match)
        self.ceph.snapshots["owned"]["protected"] = True
        self.assertEqual(10, s["snapshotId"])
        self.assertEqual(s, self.store.create(self.ceph.image, "owned", self.match))
        self.assertTrue(self.store.prune(self.ceph.image, "owned", self.match))
        self.assertEqual([("unprotect", "owned"), ("rm", "owned")], self.ceph.destructive)
        self.assertIn("user-snapshot", self.ceph.snapshots)
        self.assertNotIn(metadata_key("owned"), self.ceph.metadata)

    def test_same_name_recreated_under_stale_owner_is_not_removed(self):
        receipt = self.store.create(self.ceph.image, "owned", self.match)
        del self.ceph.snapshots["owned"]
        self.ceph("rbd", "snap", "create", "rbd/guest@owned")
        for expected in (self.match, receipt):
            with self.assertRaisesRegex(SnapshotOwnershipError, "OWNERSHIP_UNPROVEN"):
                self.store.prune(self.ceph.image, "owned", expected)
        self.assertEqual([], self.ceph.destructive)

    def test_wrong_disk_or_generation_cannot_remove_owned_snapshot(self):
        self.store.create(self.ceph.image, "owned", self.match)
        for changed in (dict(self.match, device="vdb"), dict(self.match, generation=40),
                        dict(self.match, planUuid="other")):
            with self.assertRaisesRegex(SnapshotOwnershipError, "OWNERSHIP_UNPROVEN"):
                self.store.prune(self.ceph.image, "owned", changed)
        self.assertEqual([], self.ceph.destructive)


class UserSnapshotBaselineTest(unittest.TestCase):
    def test_new_baseline_waiting_for_publication_is_not_usable(self):
        request = {"planUuid": "plan", "sourceVmUuid": "vm", "sourceInstanceName": "i-1-2-VM",
                   "authorityGeneration": 7, "checkpointRef": "ftctl:plan:run:39"}
        profile = {"planUuid": "plan", "source": {"externalRef": "vm", "instanceName": "i-1-2-VM"}}
        status = {"latest_completed_checkpoint_ref": request["checkpointRef"],
                  "latest_completed_checkpoint_state": "READY"}
        for state, pending in (("WAITING_CHECKPOINT", False), ("IDLE", True)):
            with self.subTest(state=state, pending=pending):
                with self.assertRaises(SnapshotDenied) as denied:
                    classify(request, profile, dict(status, cycle_state=state), {}, "ftctl-dr-newer-point", None,
                             publication_pending=pending)
                self.assertEqual("DR_USER_SNAPSHOT_WORKER_BUSY", denied.exception.code)
                self.assertTrue(denied.exception.retryable)


if __name__ == "__main__":
    unittest.main()
