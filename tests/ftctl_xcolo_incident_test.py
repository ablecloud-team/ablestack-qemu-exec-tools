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

from contextlib import redirect_stderr
import importlib.util
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

PATH = Path(__file__).resolve().parents[1] / "lib/ftctl/xcolo_incident.py"
SPEC = importlib.util.spec_from_file_location("xcolo_incident", PATH)
incident = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(incident)

VM = "i-2-50-VM"
VM_UUID = "cbb5b83f-9e47-4b47-8ae7-133027bb7dda"
GEN = f"protect-{VM}-unit-test"
BOOT_ID = "cbb5b83f-9e47-4b47-8ae7-133027bb7ddd"


class IncidentHookTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.addCleanup(patch.stopall)
        patch.object(incident, "STATE", Path(self.temp.name)).start()
        patch.object(incident, "boot_id", return_value=BOOT_ID).start()
        self.path = incident.state_path(VM)
        incident.write_record(self.path, {"generation": GEN, "vm_uuid": VM_UUID, "boot_id": BOOT_ID})

    def release(self, reason, identity=VM_UUID):
        with patch("sys.stdin", io.StringIO(f"<domain><uuid>{identity}</uuid></domain>")):
            return incident.hook(VM, "release", "end", reason)

    def test_crash_fences_source_and_allows_only_controlled_cutback(self):
        self.assertEqual(self.release("crashed"), 0)
        self.assertTrue(incident.read_record(self.path)["fenced"])
        with redirect_stderr(io.StringIO()):
            self.assertEqual(incident.hook(VM, "prepare", "begin", "-"), 1)
            incident.cutback("allow-cutback", VM, GEN)
            self.assertEqual(incident.hook(VM, "prepare", "begin", "-"), 0)
            self.assertEqual(incident.hook(VM, "restore", "begin", "-"), 1)
            self.assertEqual(incident.hook(VM, "started", "begin", "-"), 0)
            self.assertEqual(incident.hook(VM, "prepare", "begin", "-"), 1)
            incident.cutback("revoke-cutback", VM, GEN)
            self.assertEqual(incident.hook(VM, "prepare", "begin", "-"), 1)
        incident.cutback("complete-cutback", VM, GEN)
        self.assertFalse(self.path.exists())

    def test_expected_unknown_and_unrelated_stops_do_not_fence(self):
        for reason, identity in (("shutdown", VM_UUID), ("destroyed", VM_UUID),
                                  ("unknown", VM_UUID), ("crashed", BOOT_ID)):
            with self.subTest(reason=reason, identity=identity):
                self.assertEqual(self.release(reason, identity), 0)
                self.assertFalse(incident.read_record(self.path).get("fenced"))

    def test_hook_leaves_unmanaged_domain_names_alone(self):
        self.assertEqual(incident.hook("guest name", "prepare", "begin", "-"), 0)

    def test_removal_cannot_clear_a_confirmed_fence(self):
        self.release("crashed")
        incident.remove_arm(VM)
        self.assertTrue(incident.read_record(self.path)["fenced"])


if __name__ == "__main__":
    unittest.main()
