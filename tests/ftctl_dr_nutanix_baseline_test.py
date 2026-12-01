#!/usr/bin/env python3
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements. See the NOTICE file
# distributed with this work for additional information.
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib/ftctl"))

from dr_checkpoint import CheckpointError, digest, publish, request_from_map
from dr_checkpoint_store import Store
from dr_nutanix_baseline import STATE_KEY, apply, validate_extents


class NutanixBaselineTest(unittest.TestCase):
    def test_rejects_overlapping_unaligned_and_out_of_bounds_regions(self):
        extent = {"offset": 0, "length": 1024, "type": "regular"}
        for regions in (
            [extent, extent],
            [dict(extent, offset=1)],
            [dict(extent, offset=1024)],
            [dict(extent, type="undocumented")],
        ):
            with self.subTest(regions=regions), self.assertRaises(ValueError):
                validate_extents(regions, 1536)
        self.assertEqual([], validate_extents([], 1536))

    @unittest.skipUnless(shutil.which("qemu-img") and shutil.which("qemu-io"), "QEMU image tools required")
    def test_commit_controls_baseline_and_delta_readback(self):
        with tempfile.TemporaryDirectory() as location:
            root = Path(location)
            fmt = "qcow2"
            mapping = {"disks": [{"targetPath": str(root / f"disk{i}.qcow2"),
                                   "targetType": "file", "device": f"disk{i}"} for i in range(2)]}
            rows = []
            for disk in mapping["disks"]:
                source = root / disk["device"]
                source.write_bytes(bytes(4 * 1024**2))
                target = disk["targetPath"]
                subprocess.run(["qemu-img", "create", "-q", "-f", fmt, target, "4M"], check=True)
                rows.append(dict(source=str(source), target=target, format=fmt,
                                 device=disk["device"], size=source.stat().st_size, extents=[]))

            def cycle(number):
                contract = request_from_map("pytest-plan", f"run-{number}", number, mapping)
                candidate = {"checkpointRef": contract["checkpointRef"], "sequence": number,
                             "run": f"run-{number}", "targetIdentity": digest(contract["disks"]),
                             "snapshot": {"uuid": f"snap-{number}", "name": f"owned-{number}", "vm": "test-vm"}}
                return contract, candidate

            first, base = cycle(1)
            self.assertEqual(0, apply(first, base, "", rows, "full", root, 30))
            self.assertIsNone(Store(first).record(STATE_KEY)["baseline"])
            first_proof = publish(first, root / "proofs", nutanix_baseline=base)
            saved = Store(first).record(STATE_KEY)["baseline"]
            self.assertEqual(first_proof["manifestSha256"], saved["proofSha256"])

            offset = 1024**2
            with open(rows[1]["source"], "r+b") as source:
                source.seek(offset)
                source.write(b"\x7b" * 8192)
            rows[1]["extents"] = [{"offset": offset, "length": 8192, "type": "regular"}]
            second, candidate = cycle(2)
            self.assertEqual(8192, apply(second, candidate, digest(saved), rows, "incremental", root, 30))
            self.assertEqual(saved, Store(first).record(STATE_KEY)["baseline"])
            for row in rows:
                subprocess.run(["qemu-img", "compare", "-q", "-f", "raw", "-F", fmt,
                                row["source"], row["target"]], check=True)
            second_proof = publish(second, root / "proofs", nutanix_baseline=candidate)
            self.assertEqual(second_proof, publish(second, root / "proofs", nutanix_baseline=candidate))

            third, canceled = cycle(3)
            current = Store(second).record(STATE_KEY)["baseline"]
            for row in rows:
                row["extents"] = []
            self.assertEqual(0, apply(third, canceled, digest(current), rows, "incremental", root, 30))
            Store(third).record(STATE_KEY, {"baseline": current, "pending": dict(canceled, canceled=True)})
            with self.assertRaisesRegex(CheckpointError, "GENERATION_STALE"):
                publish(third, root / "proofs", nutanix_baseline=canceled)
            self.assertEqual(current, Store(third).record(STATE_KEY)["baseline"])
            again, reseed = cycle(4)
            with self.assertRaisesRegex(CheckpointError, "GENERATION_STALE"):
                apply(again, reseed, digest(current), rows, "incremental", root, 30)
            self.assertEqual(0, apply(again, reseed, "", rows, "full", root, 30))
            new_proof = publish(again, root / "proofs", nutanix_baseline=reseed)
            self.assertEqual(new_proof["manifestSha256"], Store(again).record(STATE_KEY)["baseline"]["proofSha256"])

            failed, partial = cycle(5)
            Path(rows[1]["target"]).write_bytes(b"invalid qcow2")
            with self.assertRaisesRegex(CheckpointError, "TARGET_TRANSFER_FAILED"):
                apply(failed, partial, "", rows, "full", root, 30)
            with self.assertRaisesRegex(CheckpointError, "TRANSFER_EVIDENCE_INCOMPLETE"):
                publish(failed, root / "proofs", nutanix_baseline=partial)
            self.assertEqual(new_proof["manifestSha256"], Store(failed).record(STATE_KEY)["baseline"]["proofSha256"])


if __name__ == "__main__":
    unittest.main()
