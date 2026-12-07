#!/usr/bin/env python3
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements. See the NOTICE file
# distributed with this work for additional information.
import copy
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib/ftctl"))
import dr_checkpoint
import dr_disk_shape as shape


def mapping(*capacities):
    disks, exports = [], []
    for index, capacity in enumerate(capacities):
        key = f"disk-{index}"
        source = f"rbd:source/{key}"
        target = f"rbd:target/{key}"
        disks.append(dict(device=key, sourceType="rbd", sourcePath=source, targetType="rbd",
                          targetPath=target, sizeBytes=capacity))
        exports.append(dict(device=key, host="127.0.0.1", targetPath=target, uri=f"nbd://127.0.0.1:2000/{key}",
                            exportGeneration=8))
    return dict(planUuid="plan-1", source=dict(externalRef="vm-1"), count=len(disks), disks=disks, transport={"exports": exports})


def inspect(backings):
    return lambda path: (backings[path], ["rbd", path])


def capture(spec):
    sizes = {d["sourcePath"]: d["sizeBytes"] for d in spec["disks"]}
    return real_capture(spec, inspect=inspect(sizes), active=lambda _: None)[0]


class DiskShapeTest(unittest.TestCase):
    def test_size_and_live_disk_count_are_verified_before_transfer(self):
        spec = mapping(4096, 4096)
        with self.assertRaisesRegex(shape.ShapeError, "writable source disk count"):
            shape.capture(spec, inspect=inspect({}), active=lambda _: [{"file": "rbd:source/disk-0"}])
        with self.assertRaisesRegex(shape.ShapeError, "Source virtual capacity"):
            shape.capture(spec, inspect=inspect({"rbd:source/disk-0": 8192}), active=lambda _: None)
        with self.assertRaisesRegex(shape.ShapeError, "physical source backing"):
            shape.capture(spec, inspect=lambda _: (4096, ["rbd", "shared"]), active=lambda _: None)
        spec["transport"]["exports"][1]["exportGeneration"] = 9
        with self.assertRaisesRegex(shape.ShapeError, "different sets") as exc:
            capture(spec)
        self.assertEqual(100, exc.exception.code)

    def test_new_generation_requires_explicit_reseed_and_preserves_existing_identity(self):
        original = capture(mapping(4096, 4096))
        expanded = capture(mapping(8192, 4096, 4096))
        self.assertNotEqual(original["generation"], expanded["generation"])
        with self.assertRaises(shape.ShapeError) as exc:
            shape.allow_shape(original, expanded, False)
        self.assertEqual(125, exc.exception.code)
        shape.allow_shape(original, expanded, True)
        with self.assertRaisesRegex(shape.ShapeError, "shrinking"):
            shape.allow_shape(expanded, original, True)
        replaced = copy.deepcopy(original)
        replaced["disks"][0]["sourceIdentity"] = ["rbd", "replaced-image"]
        with self.assertRaisesRegex(shape.ShapeError, "Replacing"):
            shape.allow_shape(original, replaced, True)

    def test_interrupted_transfer_needs_reseed_and_never_commits_the_attempt(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            disk_map = path / "map.json"
            spec = mapping(4096, 4096)
            disk_map.write_text(json.dumps(spec))
            journal = path / "disk-shape-transfer.json"
            old = capture(spec)
            committed = journal.with_name("disk-shape-committed.json")
            committed.write_text(json.dumps({"shape": old, "authorityEpoch": 1}))
            with mock.patch.object(shape, "capture", side_effect=lambda value, **kwargs: (
                    capture(value), value["transport"]["exports"])), mock.patch("builtins.print") as printed:
                shape.stage("begin", disk_map, journal, "plan-1", "run-1", 9, epoch=1)
                printed.assert_called_with("ready")
                spec["transport"]["exports"][0]["exportGeneration"] += 1
                disk_map.write_text(json.dumps(spec))
                with self.assertRaises(shape.ShapeError):
                    shape.stage("verify", disk_map, journal, "plan-1", "run-1", 9, epoch=1)
                spec["transport"]["exports"][1]["exportGeneration"] += 1
                disk_map.write_text(json.dumps(spec))
                shape.stage("begin", disk_map, journal, "plan-1", "run-2", 10, epoch=1)
                printed.assert_called_with("reseed")
            self.assertEqual(old, json.loads(committed.read_text())["shape"])

    def test_target_rejects_mismatch_before_creating_any_disk_artifacts(self):
        spec = mapping(4096, 4096)
        proof = capture(spec)
        contract = dr_checkpoint.request_from_map("plan-1", "run-2", 2, spec)
        backend = mock.Mock(spec=["shared_manifest", "prepare", "verify", "publish_file_set"])
        with tempfile.TemporaryDirectory() as directory, mock.patch.object(
                shape, "target_validate", side_effect=lambda receipt, request: real_validate(
                    receipt, request, inspect=inspect({"rbd:target/disk-0": 4096, "rbd:target/disk-1": 8192}))):
            with self.assertRaisesRegex(shape.ShapeError, "Target virtual capacity"):
                dr_checkpoint.publish(contract, directory, backend, disk_shape=proof)
        backend.prepare.assert_not_called()
        backend.shared_manifest.assert_not_called()


real_validate = shape.target_validate
real_capture = shape.capture

if __name__ == "__main__":
    unittest.main()
