# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements. See the NOTICE file
# distributed with this work for additional information.

from copy import deepcopy
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib" / "ftctl"))
from dr_nutanix_snapshot import snapshot_sources


class NutanixSnapshotTest(unittest.TestCase):
    def setUp(self):
        self.disk_ids = (
            "c5814456-6eef-41ab-a57d-c49f49caa3f1",
            "1879c6ed-acd8-414a-b95d-2d147a92fdf1",
        )
        self.vm = {"vm_disk_info": []}
        self.snapshot = {"status": {"snapshot_file_list": []}}
        self.mapping = {"disks": []}
        for index, disk in enumerate(self.disk_ids):
            size = (index + 1) * 1073741824
            live = "/data/.acropolis/vmdisk/" + disk
            path = "/data/.snapshot/snapshot/.acropolis/vmdisk/" + disk
            self.vm["vm_disk_info"].append(
                {"disk_address": {"vmdisk_uuid": disk, "ndfs_filepath": live}, "size": size}
            )
            self.snapshot["status"]["snapshot_file_list"].append(
                {"file_path": live, "snapshot_file_path": path}
            )
            self.mapping["disks"].append(
                {"device": f"disk{index}", "sourcePath": disk, "targetPath": f"/gfs/disk{index}.qcow2",
                 "targetType": "file", "targetFormat": "qcow2", "sizeBytes": size}
            )

    def test_physical_ids_match_even_when_snapshot_order_changes(self):
        rows = self.snapshot["status"]["snapshot_file_list"]
        rows.reverse()
        rows.append({"file_path": "/service/.acropolis/vmdisk/38a4bf2a-fb42-4ebe-bcce-a6b2f423c04d"})
        matched = snapshot_sources(self.mapping, self.vm, self.snapshot)
        self.assertEqual([item["source"].split("/")[-1] for item in matched], list(self.disk_ids))

    def test_reject_live_path_duplicate_and_wrong_disk_set(self):
        for variant in ("live", "duplicate", "wrong_mapping"):
            with self.subTest(variant=variant):
                doc = deepcopy(self.snapshot)
                mapping = deepcopy(self.mapping)
                rows = doc["status"]["snapshot_file_list"]
                if variant == "live":
                    rows[0]["snapshot_file_path"] = rows[0]["file_path"]
                elif variant == "duplicate":
                    rows.append(deepcopy(rows[0]))
                else:
                    mapping["disks"][0]["sizeBytes"] -= 1
                with self.assertRaises(ValueError):
                    snapshot_sources(mapping, self.vm, doc)


if __name__ == "__main__":
    unittest.main()
