#!/usr/bin/env python3
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements. See the NOTICE file
# distributed with this work for additional information.
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "lib" / "ftctl"))

from dr_source_migration import CONTRACT, MigrationError, capture, read_request


class FakeQmp:
    def __init__(self, nodes, jobs=None):
        self.nodes = nodes
        self.jobs = jobs or []

    def execute(self, command):
        return {
            "query-status": {"running": True},
            "query-migrate": {},
            "query-block-jobs": self.jobs,
            "query-jobs": [],
            "query-block": [{"inserted": node} for node in self.nodes],
            "query-named-block-nodes": self.nodes,
        }[command]


class MigrationTest(unittest.TestCase):
    def setUp(self):
        self.request = {"contractVersion": CONTRACT, "phase": "CAPTURE",
                        "planUuid": "test-plan", "runUuid": "migration-1",
                        "sourceVmUuid": "11111111-2222-3333-4444-555555555555",
                        "sourceInstanceName": "i-2-1347-VM", "authorityGeneration": 7,
                        "checkpointRef": "ftctl:test-plan:old-run:22"}
        self.worker = {key: value for key, value in self.request.items() if key not in ("phase", "contractVersion")}
        self.worker.update(controlGeneration=5, rbdBaselines={"vda": "ftctl-dr-123-22"})

    @staticmethod
    def node(name, path, driver):
        return {"node-name": name, "active": True, "ro": False, "drv": driver,
                "image": {"filename": path, "virtual-size": 1024}}

    def test_rbd_relocation_keeps_the_recorded_snapshot(self):
        self.request["disks"] = [{"device": "vda", "sourcePath": "rbd:pool/root",
                                  "sourceType": "rbd", "sizeBytes": 1024}]
        source = self.node("old-node", "/dev/rbd/pool/root", "host_device")
        destination = self.node("new-node", "rbd:pool/root", "rbd")
        def inspect(*args, **kwargs):
            if args[:2] == ("rbd", "info"):
                return '{"id":"image-42","size":1024}'
            if args[:3] == ("rbd", "snap", "ls"):
                return '[{"id":37,"name":"ftctl-dr-123-22"}]'
            if args == ("ceph", "fsid"):
                return "cluster-a"
            self.fail(args)
        with patch("dr_source_migration.run", side_effect=inspect):
            before = capture(self.request, self.worker, FakeQmp([source]))
            after = capture(self.request, self.worker, FakeQmp([destination]))
        self.assertEqual(before, after)
        self.assertEqual(before["vda"]["snapshotId"], 37)
        self.assertEqual(before["vda"]["imageId"], "image-42")
        with patch("dr_source_migration.run", side_effect=['{"id":"image-42","size":1024}', "[]"]):
            with self.assertRaisesRegex(MigrationError, "snapshot is missing"):
                capture(self.request, self.worker, FakeQmp([destination]))

    def test_gfs2_relocation_requires_an_active_persistent_bitmap(self):
        with tempfile.TemporaryDirectory() as tmp:
            disk = Path(tmp) / "root.qcow2"
            disk.touch()
            self.request["disks"] = [{"device": "vda", "sourcePath": str(disk),
                                      "sourceType": "file", "sizeBytes": 1024}]
            node = self.node("old-node", str(disk), "qcow2")
            bitmap = {"name": "ftctl-dr-555-vda", "persistent": True, "recording": True, "granularity": 65536}
            node["dirty-bitmaps"] = [bitmap]
            with patch("dr_source_migration.run", side_effect=lambda *args, **kwargs:
                       "gfs2 fs-uuid" if args[0] == "findmnt" else "555 1"):
                before = capture(self.request, self.worker, FakeQmp([node]))
                node["node-name"] = "new-node"
                bitmap["count"] = 1024
                self.assertEqual(capture(self.request, self.worker, FakeQmp([node])), before)
                bitmap["inconsistent"] = True
                with self.assertRaises(MigrationError) as context:
                    capture(self.request, self.worker, FakeQmp([node]))
                self.assertEqual(context.exception.code, "DR_MIGRATION_RESEED_REQUIRED")

    def test_active_job_and_stale_worker_are_rejected(self):
        self.request["disks"] = [{"device": "vda", "sourcePath": "rbd:pool/root",
                                  "sourceType": "rbd", "sizeBytes": 1024}]
        node = self.node("old-node", "/dev/rbd/pool/root", "host_device")
        with self.assertRaises(MigrationError) as context:
            capture(self.request, self.worker, FakeQmp([node], jobs=[{"device": "vda"}]))
        self.assertEqual(context.exception.code, "DR_MIGRATION_BLOCK_JOB_ACTIVE")
        self.worker["authorityGeneration"] = 6
        with self.assertRaisesRegex(MigrationError, "receipt does not match"):
            capture(self.request, self.worker, FakeQmp([node]))

    def test_repeated_or_ambiguous_disks_are_rejected(self):
        disk = {"device": "vda", "sourcePath": "rbd:pool/root", "sourceType": "rbd", "sizeBytes": 1024}
        self.request["disks"] = [disk, disk]
        with tempfile.TemporaryDirectory() as tmp:
            contract = Path(tmp) / "request.json"
            contract.write_text(json.dumps(self.request), encoding="utf-8")
            with self.assertRaises(MigrationError):
                read_request(contract, "test-plan", "migration-1")


if __name__ == "__main__":
    unittest.main()
