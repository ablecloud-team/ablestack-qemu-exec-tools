#!/usr/bin/env python3
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements. See the NOTICE file
# distributed with this work for additional information.
from contextlib import contextmanager
import json
from tempfile import TemporaryDirectory
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib" / "ftctl"))
from dr_rbd_snapshot import prepare_test_clone, SnapshotOwnershipError


class TestKrbdClone(unittest.TestCase):
    def setUp(self):
        self.source = "rbd/dr-demo"
        self.clone = self.source + "-ftctl-test-run1"
        self.base = dict(id="b", block_name_prefix="b1", snapshot_count=645)
        self.child = dict(id="c", block_name_prefix="c1",
                          parent=dict(pool="rbd", image="dr-demo", snapshot="seal"))
        self.flat = dict(id="c", block_name_prefix="c1")
        self.run = self.enter_patch("dr_rbd_snapshot.subprocess.run")
        self.info = self.enter_patch("dr_rbd_snapshot.subprocess.check_output")

    def enter_patch(self, name):
        p = patch(name)
        self.addCleanup(p.stop)
        return p.start()

    def prepare(self):
        self.info.side_effect = [json.dumps(i) for i in (self.base, self.child, self.flat)]
        prepare_test_clone(self.source, self.clone, "seal", ["rbd", "b", "b1"], ["rbd", "c", "c1"])

    def test_small_parent_keeps_cow(self):
        self.base["snapshot_count"] = 479
        self.prepare()
        self.run.assert_not_called()

    def test_large_parent_and_unknown_count_detach_only_test_disk(self):
        for n in (480, 569, 586, 645, None):
            with self.subTest(n=n):
                self.run.reset_mock()
                self.base["snapshot_count"] = n
                self.prepare()
                self.run.assert_called_once_with(["rbd", "flatten", "--no-progress", self.clone],
                    check=True, timeout=180, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)

    def test_nested_ancestor(self):
        self.base.update(snapshot_count=2, parent={"image": "ancestor"})
        self.prepare()
        self.run.assert_called_once()

    def test_foreign_image(self):
        self.clone = "rbd/production"
        with self.assertRaises(SnapshotOwnershipError):
            self.prepare()
        self.run.assert_not_called()

    def test_wrong_seal(self):
        self.child["parent"]["snapshot"] = "other"
        with self.assertRaises(SnapshotOwnershipError):
            self.prepare()
        self.run.assert_not_called()

    def test_replaced_child(self):
        self.child["id"] = "other"
        with self.assertRaises(SnapshotOwnershipError):
            self.prepare()
        self.run.assert_not_called()

    def test_replaced_parent(self):
        self.base["id"] = "other"
        with self.assertRaises(SnapshotOwnershipError):
            self.prepare()
        self.run.assert_not_called()

    def test_partial_flatten(self):
        self.flat = self.child
        with self.assertRaises(SnapshotOwnershipError):
            self.prepare()

    def test_timeout(self):
        self.run.side_effect = subprocess.TimeoutExpired("rbd", 180)
        with self.assertRaises(SnapshotOwnershipError):
            self.prepare()



class TestArtifactContract(unittest.TestCase):
    def materialize(self, fail_second):
        runtime = Path(__file__).resolve().parents[1] / "lib" / "ftctl" / "dr_runtime.sh"
        fn = runtime.read_text().split("ftctl_dr_runtime_materialize_test_artifacts() {", 1)[1]
        code = fn.split("<<'PY' || rc=$?\n", 1)[1].split("\nPY\n", 1)[0]
        ref = "ftctl:plan:producer:10"
        removed, copies = [], {}
        active = []

        @contextmanager
        def lock(*args, **kwargs):
            active.append(True)
            try:
                yield lambda: None
            finally:
                active.pop()

        def command(args, **kwargs):
            args = list(args)
            self.assertEqual(args[0], "rbd")
            if args[1:3] == ["image-meta", "get"]:
                return subprocess.CompletedProcess(args, 0, stdout=ref)
            if args[1:3] == ["image-meta", "list"]:
                return subprocess.CompletedProcess(args, 0, stdout="{}")
            if args[1] == "clone":
                self.assertTrue(active)
                copies[args[3]] = args[2]
            elif args[1] == "flatten":
                self.assertFalse(active)
                self.assertIn(args[-1], copies)
                if fail_second and "disk1" in args[-1]:
                    raise subprocess.TimeoutExpired(args, 180)
                copies[args[-1]] = None
            elif args[1] == "rm":
                removed.append(args[2])
            elif args[1] != "info":
                self.fail(str(args))
            return subprocess.CompletedProcess(args, 0)

        def info(args, **kwargs):
            spec = args[-1]
            data = dict(id=spec, block_name_prefix="prefix-" + spec, snapshot_count=645)
            if copies.get(spec):
                base, snap = copies[spec].split("@")
                data.update(parent=dict(pool="rbd", image=base.split("/")[1], snapshot=snap))
            return json.dumps(data)

        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            session, spec, state = root / "session", root / "spec", root / "state"
            session.write_text(json.dumps(dict(planUuid="plan", runUuid="run",
                request=dict(checkpointExistingSealRequired=True),
                restorePoint=dict(ref=ref, checkpointSequence=10))))
            spec.write_text(json.dumps(dict(contractVersion=3, checkpointRef=ref, checkpointSequence=10,
                disks=[dict(device=f"disk{i}", provider="RBD", canonicalLocator=f"rbd:rbd/disk{i}") for i in range(2)])))
            args = ["-", str(session), str(root / "artifacts"), str(state), "now", str(spec), str(runtime)]
            with patch.object(sys, "argv", args), patch.object(sys, "path", sys.path.copy()), \
                    patch("shutil.which", return_value="/fake/rbd"), patch("subprocess.run", side_effect=command), \
                    patch("subprocess.check_output", side_effect=info), patch("dr_checkpoint_store.storage_lock", lock):
                if fail_second:
                    with patch("sys.stderr"), self.assertRaises(SystemExit) as exc:
                        exec(compile(code, "dr_runtime.sh:materialize", "exec"), {})
                    self.assertEqual(46, exc.exception.code)
                else:
                    exec(compile(code, "dr_runtime.sh:materialize", "exec"), {})
            result = json.loads(session.read_text())["testArtifacts"]
            self.assertEqual(len(copies), 2)
            if fail_second:
                self.assertEqual(result["state"], "FAILED")
                self.assertEqual(removed, ["rbd/disk1-ftctl-test-run", "rbd/disk0-ftctl-test-run"])
            else:
                self.assertEqual(result["state"], "CREATED")
                self.assertEqual(result["count"], 2)
                self.assertFalse(any(copies.values()))
                self.assertFalse(removed)

    def test_two_disks_and_retained_seal(self):
        self.materialize(False)

    def test_second_timeout_cleans_only_owned_clones(self):
        self.materialize(True)


if __name__ == "__main__":
    unittest.main()
