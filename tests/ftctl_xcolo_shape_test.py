# SPDX-License-Identifier: Apache-2.0
from copy import deepcopy
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib" / "ftctl"))
from xcolo_release import ReleaseError
from xcolo_shape import expected_shape, image_path, verify_requested_shape


class PlannedShapeTest(unittest.TestCase):
    def setUp(self):
        self.guest_disk = {
            "target": "sda", "bus": "scsi", "format": "qcow2", "virtual_size": 4096,
            "address": {"type": "drive", "controller": "0", "bus": "0", "target": "0", "unit": "0"},
        }
        self.request = {
            "guest_shape": {
                "vcpus": {"current": 2, "maximum": 4},
                "memory": {"configured": 1024, "allocated": 1024, "maximum": 2048},
                "disks": {"sda": {
                    "volume_uuid": "ebb58c80-5163-40f9-a165-94d104b4da06",
                    "standby_volume_uuid": "cf1a62ab-f9cb-44a1-8858-183aa62d58fa",
                    "source_path": "/gfs/source", "standby_path": "/dev/rbd/replicas/copy",
                    "standby_format": "raw", "guest": self.guest_disk,
                }},
            }
        }
        self.observed = {
            "vcpus": {"current": 2, "maximum": 4},
            "memory": {"configured": 1024, "allocated": 1024, "maximum": 2048},
            "disks": {"sda": deepcopy(self.guest_disk)},
        }
        self.layouts = {"sda": ("/gfs/source", "/dev/rbd/replicas/copy")}

    def test_approved_guest_and_mixed_storage_mapping(self):
        verify_requested_shape(self.observed, expected_shape(self.request), self.layouts)
        self.assertEqual("/dev/rbd/replicas/copy", image_path('json:{"file":{"driver":"rbd","pool":"replicas","image":"copy"}}'))

    def test_rejects_same_volume_on_both_sides(self):
        volume = self.request["guest_shape"]["disks"]["sda"]
        volume["standby_volume_uuid"] = volume["volume_uuid"]
        with self.assertRaisesRegex(ReleaseError, "invalid planned volume"):
            expected_shape(self.request)

    def test_rejects_unapproved_cpu_or_memory_dimensions(self):
        self.observed["vcpus"]["current"] = 3
        with self.assertRaisesRegex(ReleaseError, "actual vcpus"):
            verify_requested_shape(self.observed, expected_shape(self.request), self.layouts)

    def test_rejects_relocated_guest_device_and_unapproved_backend(self):
        self.observed["disks"]["sda"]["address"]["unit"] = "1"
        with self.assertRaisesRegex(ReleaseError, "size, format or address"):
            verify_requested_shape(self.observed, expected_shape(self.request), self.layouts)
        self.observed["disks"]["sda"] = deepcopy(self.guest_disk)
        self.layouts["sda"] = ("/gfs/source", "/dev/rbd/replicas/unexpected")
        with self.assertRaisesRegex(ReleaseError, "storage paths"):
            verify_requested_shape(self.observed, expected_shape(self.request), self.layouts)


if __name__ == "__main__":
    unittest.main()
