#!/usr/bin/env python3
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements. See the NOTICE file
# distributed with this work for additional information.
"""Ownership recorded only after an RBD snapshot has actually been created."""
import argparse
import hashlib
import json
import re
import subprocess
import sys


class SnapshotOwnershipError(RuntimeError):
    pass


class SnapshotOwnershipUnproven(SnapshotOwnershipError):
    pass


class SnapshotBaselineUnavailable(SnapshotOwnershipError):
    pass


def command(*args):
    result = subprocess.run(args, capture_output=True, text=True, check=False)
    if result.returncode:
        raise SnapshotOwnershipError(result.stderr.strip() or "RBD command failed")
    return result.stdout.strip()


def owner(plan, checkpoint, device, generation, role):
    return {"version": 1, "planUuid": plan, "checkpointRef": checkpoint,
            "device": device, "generation": generation, "role": role}


def metadata_key(snapshot):
    return "ftctl-dr-snapshot-owner-" + hashlib.sha256(snapshot.encode()).hexdigest()[:32]


def check_location(image, snapshot):
    if not re.fullmatch(r"[A-Za-z0-9_.:-]+(?:/[A-Za-z0-9_.:-]+){1,2}", image) or image.startswith("-"):
        raise SnapshotOwnershipError("DR_RBD_SNAPSHOT_LOCATION_INVALID")
    if not re.fullmatch(r"[A-Za-z0-9_.:-]+", snapshot) or snapshot.startswith("-"):
        raise SnapshotOwnershipError("DR_RBD_SNAPSHOT_LOCATION_INVALID")


# Some krbd clients have only 4092 bytes for the snap context (12-byte
# header + 8 bytes per snapshot ID). Leave room for concurrent checkpoints.
KRBD_PARENT_SNAPSHOT_LIMIT = 480


def prepare_test_clone(source, clone, snapshot, source_id, clone_id):
    """Detach only this run's test disk if krbd could stall probing ancestors."""
    check_location(source, snapshot)
    if not clone.startswith(source + "-ftctl-test-") or not re.fullmatch(
            r"[A-Za-z0-9-]{1,36}", clone[len(source + "-ftctl-test-"):]):
        raise SnapshotOwnershipError("DR_TEST_CLONE_NAME_INVALID")

    def info(spec, expected):
        data = json.loads(subprocess.check_output(
            ["rbd", "info", "--format", "json", spec], text=True, timeout=20))
        if (not isinstance(data, dict) or not data.get("id") or not data.get("block_name_prefix")
                or ["rbd", data["id"], data["block_name_prefix"]] != expected):
            raise SnapshotOwnershipError("DR_TEST_CLONE_IDENTITY_CHANGED")
        return data

    try:
        parent = info(source, source_id)
        count = parent.get("snapshot_count")
        # Unknown counts and nested parent chains cannot be certified safe.
        if (not parent.get("parent") and type(count) is int
                and 0 <= count < KRBD_PARENT_SNAPSHOT_LIMIT):
            return
        child = info(clone, clone_id)
        origin = child.get("parent") or {}
        if (not isinstance(origin, dict) or origin.get("snapshot") != snapshot
                or origin.get("image") != source.rsplit("/", 1)[-1]
                or origin.get("pool") != source.split("/", 1)[0]
                or clone_id == source_id):
            raise SnapshotOwnershipError("DR_TEST_CLONE_PARENT_MISMATCH")
        # Use userspace librbd. No mapping, deletion of retained snapshots,
        # or changes to the replica. Image ID is stable across flatten.
        subprocess.run(["rbd", "flatten", "--no-progress", clone], check=True,
                       timeout=180, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        if info(clone, clone_id).get("parent"):
            raise SnapshotOwnershipError("DR_TEST_CLONE_PARENT_REMAINS")
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        raise SnapshotOwnershipError("DR_TEST_CLONE_PREPARATION_FAILED") from exc


class RbdSnapshot:
    def __init__(self, runner=command):
        self.command = runner

    def metadata(self, image):
        return json.loads(self.command("rbd", "image-meta", "list", image, "--format", "json") or "{}")

    def find(self, image, snapshot):
        check_location(image, snapshot)
        entries = json.loads(self.command("rbd", "snap", "ls", image, "--format", "json"))
        return next((entry for entry in entries if entry["name"] == snapshot), None)

    def identity(self, image, snapshot, found):
        info = json.loads(self.command("rbd", "info", image, "--format", "json"))
        if not info.get("id") or type(found.get("id")) is not int:
            raise SnapshotOwnershipError("DR_RBD_SNAPSHOT_IDENTITY_UNAVAILABLE")
        fsid = self.command("ceph", "fsid")
        if not fsid:
            raise SnapshotOwnershipError("DR_RBD_SNAPSHOT_IDENTITY_UNAVAILABLE")
        return {"image": image, "imageId": info["id"], "snapshot": snapshot,
                "snapshotId": found["id"], "clusterFsid": fsid}

    def read(self, image, snapshot, expected, found=None):
        found = self.find(image, snapshot) if found is None else found
        if found is None:
            raise SnapshotOwnershipError("DR_RBD_SNAPSHOT_MISSING")
        try:
            stored = json.loads(self.command("rbd", "image-meta", "get", image, metadata_key(snapshot)))
        except (ValueError, RuntimeError) as exc:
            raise SnapshotOwnershipUnproven("DR_RBD_SNAPSHOT_OWNERSHIP_UNPROVEN") from exc
        actual = self.identity(image, snapshot, found)
        if not isinstance(stored, dict) or any(stored.get(k) != v for fields in (actual, expected)
                                               for k, v in fields.items()):
            raise SnapshotOwnershipUnproven("DR_RBD_SNAPSHOT_OWNERSHIP_UNPROVEN")
        return stored

    def verify_baseline(self, image, snapshot, expected):
        found = self.find(image, snapshot)
        if found is None:
            raise SnapshotBaselineUnavailable("DR_RBD_SOURCE_BASELINE_MISSING")
        if metadata_key(snapshot) in self.metadata(image):
            try:
                self.read(image, snapshot, expected, found)
            except SnapshotOwnershipUnproven as exc:
                raise SnapshotBaselineUnavailable("DR_RBD_SOURCE_BASELINE_CHANGED") from exc

    def create_cycle(self, image, snapshot, expected, previous, alternate):
        if snapshot != previous:
            try:
                self.create(image, snapshot, expected)
                return snapshot
            except SnapshotOwnershipUnproven:
                pass
        if alternate == previous or alternate == snapshot:
            raise SnapshotOwnershipError("DR_RBD_SNAPSHOT_NAME_OCCUPIED")
        self.create(image, alternate, expected)
        return alternate

    def record_created(self, image, snapshot, expected):
        found = self.find(image, snapshot)
        if found is None:
            raise SnapshotOwnershipError("DR_RBD_SNAPSHOT_MISSING")
        recorded = dict(expected, **self.identity(image, snapshot, found))
        self.command("rbd", "image-meta", "set", image, metadata_key(snapshot),
                     json.dumps(recorded, separators=(",", ":"), sort_keys=True))
        return recorded

    def create(self, image, snapshot, expected):
        found = self.find(image, snapshot)
        if found is not None:
            return self.read(image, snapshot, expected, found)
        self.command("rbd", "snap", "create", image + "@" + snapshot)
        return self.record_created(image, snapshot, expected)

    def prune(self, image, snapshot, expected, check=lambda: None):
        found = self.find(image, snapshot)
        if found is None:
            return False
        owned = self.read(image, snapshot, expected, found)
        location = image.split("/")
        image_args = ("--pool", location[0], "--image-id", owned["imageId"])
        if len(location) == 3:
            image_args += ("--namespace", location[1])
        if found.get("protected") in (True, "true", "True"):
            check()
            self.command("rbd", "snap", "unprotect", *image_args, "--snap", snapshot)
        self.read(image, snapshot, owned)
        check()
        self.command("rbd", "snap", "rm", *image_args, "--snap-id", str(owned["snapshotId"]))
        self.command("rbd", "image-meta", "remove", image, metadata_key(snapshot))
        return True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("create", "create-cycle", "prune", "verify-if-recorded", "import-diff", "rollback"))
    parser.add_argument("image")
    parser.add_argument("snapshot")
    parser.add_argument("plan")
    parser.add_argument("device")
    parser.add_argument("role")
    parser.add_argument("checkpoint", nargs="?")
    parser.add_argument("generation", nargs="?", type=int)
    parser.add_argument("--previous")
    parser.add_argument("--alternate")
    parser.add_argument("--report-pruned", action="store_true")
    args = parser.parse_args()
    snapshots = RbdSnapshot()
    match = {"version": 1, "planUuid": args.plan, "device": args.device, "role": args.role}
    if args.action in ("create", "create-cycle", "import-diff"):
        if not args.checkpoint or args.generation is None or args.generation < 0:
            raise SnapshotOwnershipError("DR_RBD_SNAPSHOT_IDENTITY_UNAVAILABLE")
        match.update(checkpointRef=args.checkpoint, generation=args.generation)
        if args.action == "create":
            snapshots.create(args.image, args.snapshot, match)
        elif args.action == "create-cycle":
            if args.role != "source" or not args.previous or not args.alternate:
                raise SnapshotOwnershipError("DR_RBD_SOURCE_CYCLE_IDENTITY_UNAVAILABLE")
            print(snapshots.create_cycle(args.image, args.snapshot, match, args.previous, args.alternate))
        else:
            if snapshots.find(args.image, args.snapshot) is not None:
                raise SnapshotOwnershipError("DR_RBD_SNAPSHOT_NAME_OCCUPIED")
            result = subprocess.run(("rbd", "import-diff", "-", args.image), check=False)
            if result.returncode:
                return result.returncode
            snapshots.record_created(args.image, args.snapshot, match)
    elif args.action == "prune":
        if snapshots.prune(args.image, args.snapshot, match) and args.report_pruned:
            print("pruned")
    elif args.action == "verify-if-recorded":
        snapshots.verify_baseline(args.image, args.snapshot, match)
    else:
        snapshots.read(args.image, args.snapshot, match)
        if args.action == "rollback":
            command("rbd", "snap", "rollback", args.image + "@" + args.snapshot)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except SnapshotBaselineUnavailable as exc:
        print(str(exc), file=sys.stderr)
        sys.exit(91)
    except (SnapshotOwnershipError, ValueError, OSError) as exc:
        print(str(exc), file=sys.stderr)
        sys.exit(123)
