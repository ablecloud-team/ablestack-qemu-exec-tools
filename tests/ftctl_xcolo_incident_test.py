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


    def setup_plan(self, operation="switchover"):
        host = "cbb5b83f-9e47-4b47-8ae7-133027bb7ddf"
        state = incident.read_record(self.path)
        state["host_uuid"] = host
        incident.write_record(self.path, state)
        request = {
            "operation_id": "cbb5b83f-9e47-4b47-8ae7-133027bb7dde",
            "operation": operation,
            "generation": GEN,
            "source_vm_uuid": VM_UUID,
            "source_host_uuid": host,
            "target_vm_uuid": "cbb5b83f-9e47-4b47-8ae7-133027bb7dd1",
            "target_host_uuid": "cbb5b83f-9e47-4b47-8ae7-133027bb7dd2",
        }
        patch.object(incident, "trusted_request", side_effect=lambda unused: request).start()
        return request

    def begin(self):
        with patch.object(incident, "observe", return_value={"colo_role": "primary", "qmp_state": "colo"}):
            return incident.planned_operation("plan-begin", VM, "request")

    def test_planned_stop_uses_generation_bound_fence_and_no_crash_fault(self):
        self.setup_plan()
        self.assertEqual(self.begin()["plan"]["phase"], "prepared")
        self.assertEqual(self.begin()["plan"]["phase"], "prepared")
        stop = type("VirshResult", (), {"returncode": 0, "stdout": ""})()
        with patch.object(incident, "virsh", return_value=stop), patch.object(incident.os, "access", return_value=True):
            with self.assertRaisesRegex(ValueError, "does not authorize"):
                incident.planned_operation("plan-fence", VM, "request")
            self.release("shutdown")
            view = incident.planned_operation("plan-fence", VM, "request")
            self.assertEqual(view["plan"]["phase"], "fenced")
            repeated = incident.planned_operation("plan-fence", VM, "request")
            self.assertEqual(view["fence"]["fence_id"], repeated["fence"]["fence_id"])
            self.assertEqual(incident.observe(VM, "request")["fault"], "planned_stop_fenced")
            with self.assertRaisesRegex(ValueError, "cannot clear"):
                incident.planned_operation("plan-abort", VM, "request")
            self.assertEqual(incident.planned_operation("plan-complete", VM, "request")["plan"]["phase"], "completed")

    def test_restart_before_fencing_invalidates_planned_evidence(self):
        self.setup_plan()
        self.begin()
        self.release("shutdown")
        self.assertEqual(incident.hook(VM, "prepare", "begin", "-"), 0)
        stop = type("VirshResult", (), {"returncode": 0, "stdout": ""})()
        with patch.object(incident, "virsh", return_value=stop):
            with self.assertRaisesRegex(ValueError, "does not authorize"):
                incident.planned_operation("plan-fence", VM, "request")

    def test_concurrent_intent_and_stale_generation_are_rejected(self):
        request = self.setup_plan()
        self.begin()
        original = request["operation_id"]
        request["operation_id"] = "cbb5b83f-9e47-4b47-8ae7-133027bb7dd7"
        with self.assertRaisesRegex(ValueError, "another planned operation"):
            self.begin()
        request["operation_id"] = original
        request["generation"] = GEN + "-stale"
        with self.assertRaisesRegex(ValueError, "protection generation"):
            incident.planned_operation("plan-status", VM, "request")
        request["generation"] = GEN
        with patch.object(incident, "boot_id", return_value="different-boot"):
            self.assertEqual(incident.planned_operation("plan-status", VM, "request")["plan"]["phase"], "expired")
        self.assertEqual(incident.planned_operation("plan-abort", VM, "request")["plan"]["phase"], "aborted")

    def test_unplanned_crash_during_plan_remains_a_crash(self):
        self.setup_plan()
        self.begin()
        self.release("crashed")
        same = type("VirshResult", (), {"returncode": 0, "stdout": ""})()
        with patch.object(incident, "virsh", return_value=same), patch.object(incident.os, "access", return_value=True):
            self.assertEqual(incident.observe(VM, "request")["fault"], "qemu_crashed")


if __name__ == "__main__":
    unittest.main()
