# SPDX-License-Identifier: Apache-2.0
import json
import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib" / "ftctl"))
import xcolo_snapshot as snapshot
from xcolo_release import ReleaseError


class SnapshotTest(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.ledger = self.root / "operation.json"
        self.outputs = self.root / "artifacts"
        self.plan = {"operation": "snapshot", "phase": "standalone", "process": {"pid": os.getpid()},
                     "operation_id": "8bdf6363-3b4e-400e-b6bf-0487a5a14eba",
                     "vm_uuid": "f92446a8-f151-4c3a-bbe9-17ea987a08df"}
        self.domain = Mock()
        self.writers = Mock(return_value={"sda": ("root", 4096), "sdb": ("data", 4096)})
        self.running_jobs = {}
        self.transactions = []
        self.fail = False
        self.domain.qmp.side_effect = self.qmp
        mocks = patch.multiple(snapshot, named_nodes=Mock(return_value={}),
                               process_identity=Mock(return_value=self.plan["process"]),
                               command=Mock(side_effect=self.tool))
        mocks.start()
        self.addCleanup(mocks.stop)

    def tool(self, _, command, *args, timeout=20):
        if command == "create":
            Path(args[-2]).write_bytes(b"test")
        if command == "info":
            return json.dumps({"format": "qcow2", "virtual-size": 4096})
        return ""

    def qmp(self, command, **args):
        if command == "transaction":
            self.transactions.append(args)
            for action in args["actions"]:
                job = action["data"]["job-id"]
                self.running_jobs[job] = {"id": job, "status": "concluded"}
            if self.fail:
                self.running_jobs[job]["error"] = "storage failure"
        if command == "query-jobs":
            return list(self.running_jobs.values())
        if command == "job-dismiss":
            del self.running_jobs[args["id"]]
        return {}

    def take(self, **request):
        result = snapshot.capture(self.domain, self.plan, self.ledger, self.outputs, request, self.writers)
        return result["disk_snapshot"]

    def test_one_transaction_backs_up_both_actual_writers(self):
        result = self.take()
        self.assertEqual({"sda", "sdb"}, set(result["images"]))
        self.assertEqual(self.transactions[0]["properties"], {"completion-mode": "grouped"})
        self.assertEqual([a["data"]["device"] for a in self.transactions[0]["actions"]], ["root", "data"])
        self.assertEqual(self.take(), result)
        self.assertEqual(len(self.transactions), 1)

    def test_failure_keeps_all_disks_private_and_retries_after_cleanup(self):
        self.fail = True
        with self.assertRaisesRegex(ReleaseError, "could not complete all"):
            self.take()
        persisted = json.loads(self.ledger.read_text())["disk_snapshot"]
        self.assertNotIn("images", persisted)
        self.assertEqual("pending", persisted["state"])
        self.fail = False
        self.assertEqual({"sda", "sdb"}, set(self.take()["images"]))
        self.assertEqual(len(self.transactions), 2)
        self.assertEqual(self.running_jobs, {})

    def test_cancelling_a_backup_uses_the_generic_qmp_job_id(self):
        self.running_jobs["disk"] = {"id": "disk", "status": "running"}
        def cancel(command, **args):
            if command == "job-cancel":
                self.assertEqual(args, {"id": "disk"})
                self.running_jobs["disk"]["status"] = "concluded"
            return self.qmp(command, **args)
        self.domain.qmp.side_effect = cancel
        snapshot.stop_jobs(self.domain, {"disk"})
        self.assertEqual(self.running_jobs, {})

    def test_restores_a_new_copy_without_replacing_an_existing_volume(self):
        self.take(disk_targets=["sda"])
        archive = self.outputs / self.plan["operation_id"]
        pool = self.root / "pool"
        pool.mkdir()
        identifier = "d59198aa-c62c-4d54-9c83-cfcb319da24f"
        pool_id = "7d7fb4ca-219b-401a-ae81-05afb34f20f2"
        request = {"snapshot_id": self.plan["operation_id"], "source_vm_uuid": self.plan["vm_uuid"],
                   "disk_target": "sda", "restore_id": identifier, "pool_uuid": pool_id}
        storage = f'<pool type="dir"><uuid>{pool_id}</uuid><target><path>{pool}</path></target></pool>'
        snapshot.command.return_value = storage
        snapshot.command.side_effect = None
        existing = pool / f"{identifier}.qcow2"
        existing.write_bytes(b"existing")
        with patch.object(snapshot, "trusted_request", return_value=json.loads((archive / "manifest.json").read_text())):
            with self.assertRaisesRegex(ReleaseError, "already in use"):
                snapshot.restore(self.outputs, request)
            self.assertEqual(existing.read_bytes(), b"existing")
            existing.unlink()

            request["allocation_policy"] = "falloc"
            mismatch = True

            def tool(program, operation, *args, timeout=20):
                if operation == "compare" and mismatch:
                    raise ReleaseError("mismatch")
                if program == "virsh":
                    return storage
                if operation == "convert":
                    self.assertIn("preallocation=falloc", args)
                    self.assertEqual(args[args.index("-S") + 1], "0")
                    Path(args[-1]).write_bytes(Path(args[-2]).read_bytes())
                return ""
            snapshot.command.side_effect = tool
            with self.assertRaisesRegex(ReleaseError, "do not import"):
                snapshot.restore(self.outputs, request)
            self.assertFalse(existing.exists())
            self.assertEqual(list(pool.iterdir()), [])
            mismatch = False
            first = snapshot.restore(self.outputs, request)
            self.assertEqual(first, snapshot.restore(self.outputs, request))
            self.assertEqual(existing.read_bytes(), (archive / "sda.qcow2").read_bytes())
            self.assertTrue(first["content_verified"])
            self.assertEqual(first["allocation_policy"], "falloc")
            with self.assertRaisesRegex(ReleaseError, "already targets"):
                snapshot.restore(self.outputs, dict(request, allocation_policy="off"))
            self.assertEqual(first["state"], "completed")
            mismatch = True
            with self.assertRaisesRegex(ReleaseError, "do not import"):
                snapshot.restore(self.outputs, request)
            self.assertTrue(existing.is_file())

    def test_selected_disk_must_be_an_actual_writer(self):
        with self.assertRaisesRegex(ReleaseError, "target is absent"):
            self.take(disk_targets=["sdc"])
        self.assertFalse(self.ledger.exists())
        self.assertEqual(self.transactions, [])


if __name__ == "__main__":
    unittest.main()
