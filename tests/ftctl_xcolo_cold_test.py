# ---------------------------------------------------------------------
# Copyright 2026 ABLECLOUD
# 
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
# ---------------------------------------------------------------------
"""Observe a cloud-managed FT source and retain its crash fence across reboots."""
import sys
import unittest
from pathlib import Path
from xml.etree import ElementTree as ET

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib" / "ftctl"))
from xcolo_cold import boot_xml, committed_volumes, volume_plan
from xcolo_release import ReleaseError


VM = """<domain type="kvm" id="1"><name>source</name><uuid>00000000-0000-0000-0000-000000000001</uuid>
<os><type>hvm</type></os><devices>
<disk type="file" device="disk"><driver name="qemu" type="qcow2"><metadata_cache><max_size unit="bytes">1048576</max_size></metadata_cache></driver>
<source file="/original"/>
<backingStore type="file"/><target dev="sda" bus="scsi"/></disk>
<graphics type="vnc" listen="192.0.2.10" port="5901"><listen type="address" address="192.0.2.10"/></graphics>
<interface type="bridge"><mac address="02:00:00:00:00:01"/><source bridge="original"/></interface>
</devices></domain>"""
PEER = VM.replace(">source<", ">standby<").replace('bridge="original"', 'bridge="replica"')
DISKS = {"sda": {"path": "/mnt/replica", "format": "qcow2", "size": 32768}}
GEN = "protect-source-123"


class Domain:
    def qmp(self, command):
        if command == "query-colo-status":
            return {"mode": "none", "last-mode": "secondary"}
        if command == "query-block-jobs":
            return []
        if command == "query-block":
            return [{"inserted": {"node-name": "ftctl-colo-sda", "ro": False}}]
        if command == "query-named-block-nodes":
            return [
                {"node-name": "ftctl-childs-sda", "image": {"virtual-size": 32768},
                 "file": 'json:{"driver":"replication","mode":"secondary","file":{"driver":"qcow2",'
                         '"file":{"driver":"file","filename":"/mnt/replica"}}}'},
            ]
        raise AssertionError(command)


class ColdBootTest(unittest.TestCase):
    def test_native_definition_uses_replica_volume_and_workload_identity(self):
        boot = ET.fromstring(boot_xml(VM, PEER, "standby", DISKS, []))
        self.assertEqual("standby", boot.findtext("name"))
        self.assertIsNone(boot.get("id"))
        self.assertEqual("/mnt/replica", boot.find("devices/disk/source").get("file"))
        self.assertIsNone(boot.find("devices/disk/backingStore"))
        self.assertEqual("replica", boot.find("devices/interface/source").get("bridge"))
        self.assertEqual("0.0.0.0", boot.find("devices/graphics/listen").get("address"))
        self.assertEqual("-1", boot.find("devices/graphics").get("port"))

    def test_native_definition_maps_registered_rbd_as_raw_block(self):
        disks = {"sda": {"path": "/dev/rbd/rbd/replica-disk", "format": "raw", "size": 32768}}
        boot = ET.fromstring(boot_xml(VM, PEER, "standby", disks, []))
        self.assertEqual("block", boot.find("devices/disk").get("type"))
        self.assertEqual("/dev/rbd/rbd/replica-disk", boot.find("devices/disk/source").get("dev"))
        self.assertIsNone(boot.find("devices/disk/driver/metadata_cache"))

    def test_cold_recovery_requires_exact_committed_volume(self):
        plan = volume_plan("sda|/original|qcow2|file|/mnt/replica")
        self.assertEqual((DISKS, []), committed_volumes(Domain(), plan))
        with self.assertRaises(ReleaseError):
            committed_volumes(Domain(), {"sda": "/not-the-replica"})

    def test_duplicate_mapping_is_rejected(self):
        with self.assertRaises(ReleaseError):
            volume_plan("sda|/original|qcow2|file|/mnt/replica;sdb|/original2|qcow2|file|/mnt/replica")


if __name__ == "__main__":
    unittest.main()
