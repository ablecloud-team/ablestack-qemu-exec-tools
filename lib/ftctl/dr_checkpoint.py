#!/usr/bin/env python3
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements. See the NOTICE file
# distributed with this work for additional information.
"""Durable whole-disk-set publication. Call only behind the cycle writer barrier.

A prepared disk is not a restore point. Only the committed manifest is public.
No failure here removes an earlier generation or an artifact referenced by a VM.
"""
import argparse
import contextlib
import time
import fcntl
import hashlib
import json
import os
import stat
from pathlib import Path
import subprocess
from types import SimpleNamespace

import qcow2_checkpoint as qcow
from dr_rbd_snapshot import RbdSnapshot, SnapshotOwnershipError, owner as snapshot_owner


class CheckpointError(RuntimeError):
    pass


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def atomic_json(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_name("." + path.name + ".tmp")
    with temp.open("w") as handle:
        json.dump(value, handle, sort_keys=True, separators=(",", ":"))
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(temp, path)
    qcow.fsync_path(path.parent)


def command(*args):
    result = subprocess.run(list(args), capture_output=True, text=True, check=False)
    if result.returncode:
        raise CheckpointError(result.stderr.strip() or "checkpoint command failed")
    return result.stdout.strip()


def identity(request):
    required = ("planUuid", "producerRunUuid", "checkpointRef", "checkpointSequence", "disks")
    if any(not request.get(key) for key in required):
        raise CheckpointError("DR_CHECKPOINT_IDENTITY_INVALID: incomplete request")
    if type(request["checkpointSequence"]) is not int or request["checkpointSequence"] < 1:
        raise CheckpointError("DR_CHECKPOINT_IDENTITY_INVALID: positive sequence required")
    disks = request["disks"]
    if not isinstance(disks, list) or any(not isinstance(d, dict) for d in disks):
        raise CheckpointError("DR_CHECKPOINT_IDENTITY_INVALID: invalid disks")
    devices = [d.get("device") for d in disks]
    locators = [d.get("canonicalLocator") for d in disks]
    if any(not isinstance(d, str) or not d for d in devices + locators):
        raise CheckpointError("DR_CHECKPOINT_IDENTITY_INVALID: disk identity missing")
    if len(set(devices)) != len(devices) or len(set(locators)) != len(locators):
        raise CheckpointError("DR_CHECKPOINT_IDENTITY_INVALID: duplicate disk")
    return {k: request[k] for k in required}


class Backend:
    def storage_lock(self, contract):
        from dr_checkpoint_store import FILE_CHECKPOINT_LOCK_WAIT_SECONDS, storage_lock
        return storage_lock(contract, wait_seconds=FILE_CHECKPOINT_LOCK_WAIT_SECONDS)

    def shared_manifest(self, contract, value=None):
        first = contract["disks"][0]
        key = "ftctl-dr-set-" + digest(contract["checkpointRef"])[:32]
        if first["provider"] == "RBD":
            image = first["canonicalLocator"][4:]
            if value is not None:
                command("rbd", "image-meta", "set", image, key,
                        json.dumps(value, sort_keys=True, separators=(",", ":")))
                return value
            result = subprocess.run(["rbd", "image-meta", "get", image, key],
                                    capture_output=True, text=True)
            if result.returncode:
                # A missing key is different from inaccessible storage.
                command("rbd", "info", image)
                keys = json.loads(command("rbd", "image-meta", "list", image, "--format", "json") or "{}")
                if key in keys:
                    raise CheckpointError("DR_CHECKPOINT_MANIFEST_UNAVAILABLE")
                return None
            return json.loads(result.stdout)
        root = Path(first["storageRoot"])
        path = root / ".ftctl-dr-checkpoints" / qcow.safe_component(contract["planUuid"]) / (key + ".json")
        if value is not None:
            atomic_json(path, value)
            return value
        return json.loads(path.read_text()) if path.exists() else None

    def prepare(self, contract, disk):
        ref = contract["checkpointRef"]
        locator = disk["canonicalLocator"]
        if disk["provider"] == "RBD":
            if not locator.startswith("rbd:"):
                raise CheckpointError("DR_CHECKPOINT_DISK_INVALID: RBD locator required")
            image = locator[4:]
            if not image or "@" in image or image.startswith("-"):
                raise CheckpointError("DR_CHECKPOINT_DISK_INVALID: invalid RBD image")
            key = hashlib.sha256((contract["planUuid"] + ":" + ref + ":" + disk["device"]).encode()).hexdigest()[:32]
            snap = "ftctl-dr-seal-" + key
            spec = image + "@" + snap
            snapshots = RbdSnapshot(command)
            ownership = snapshots.create(image, snap, snapshot_owner(contract["planUuid"], ref,
                                         disk["device"], contract["checkpointSequence"], "checkpoint"))
            found = snapshots.find(image, snap)
            if found is None:
                raise CheckpointError("DR_CHECKPOINT_ARTIFACT_MISSING")
            snapshots.read(image, snap, ownership, found)
            if found.get("protected") not in (True, "true", "True"):
                command("rbd", "snap", "protect", spec)
            command("rbd", "image-meta", "set", image, snap, ref)
            return dict(disk, snapshot=spec, sealKey=snap, snapshotOwnership=ownership)
        if disk["provider"] == "FILE":
            if not locator.startswith("file:") or not disk.get("storageRoot"):
                raise CheckpointError("DR_CHECKPOINT_DISK_INVALID: rooted file locator required")
            args = SimpleNamespace(plan=contract["planUuid"], sequence=contract["checkpointSequence"],
                                   checkpoint_ref=ref, device=disk["device"], source=locator[5:],
                                   storage_root=disk["storageRoot"])
            checkpoint = Path(args.storage_root) / ".ftctl-dr-checkpoints" / qcow.safe_component(args.plan) / str(args.sequence) / (qcow.safe_component(args.device) + ".qcow2")
            loader = qcow.load_sealed if checkpoint.exists() else qcow.seal
            path, metadata_path, metadata, reused = loader(args, probe=False)
            return dict(disk, checkpointPath=str(path), metadataPath=str(metadata_path), metadata=metadata)
        raise CheckpointError("DR_CHECKPOINT_DISK_INVALID: unsupported provider")

    def verify(self, contract, record):
        if record["provider"] == "RBD":
            image, snap = record["snapshot"].rsplit("@", 1)
            command("rbd", "info", record["snapshot"])
            if command("rbd", "image-meta", "get", image, snap) != contract["checkpointRef"]:
                raise CheckpointError("DR_CHECKPOINT_IDENTITY_MISMATCH")
            if record.get("snapshotOwnership"):
                expected = snapshot_owner(contract["planUuid"], contract["checkpointRef"],
                                          record["device"], contract["checkpointSequence"], "checkpoint")
                if RbdSnapshot(command).read(image, snap, expected) != record["snapshotOwnership"]:
                    raise CheckpointError("DR_CHECKPOINT_IDENTITY_MISMATCH")
        else:
            args = SimpleNamespace(plan=contract["planUuid"], sequence=contract["checkpointSequence"],
                                   checkpoint_ref=contract["checkpointRef"], device=record["device"],
                                   source=record["canonicalLocator"][5:], storage_root=record["storageRoot"])
            path, metadata_path, metadata, reused = qcow.load_sealed(args, probe=False)
            if str(path) != record["checkpointPath"] or metadata != record["metadata"]:
                raise CheckpointError("DR_CHECKPOINT_IDENTITY_MISMATCH")

    def publish_file_set(self, contract, records):
        files = [r for r in records if r["provider"] == "FILE"]
        if not files:
            return
        roots = {str(Path(r["storageRoot"]).resolve()) for r in files}
        if len(roots) != 1:
            raise CheckpointError("DR_CHECKPOINT_DISK_INVALID: file set spans roots")
        metadata = [r["metadata"] for r in files]
        paths = [Path(r["checkpointPath"]) for r in files]
        manifest = qcow.checkpoint_set_manifest(paths, metadata, contract["planUuid"],
                                               contract["checkpointSequence"], contract["checkpointRef"])
        atomic_json(paths[0].parent / "checkpoint-set.json", manifest)


VERIFIED_PUBLICATION_KEY = "ftctl-dr-verified-publication"


def matching_physical_proof(store, contract, manifest_sha256):
    proof = store.backend.shared_manifest(contract)
    if proof is None or proof.get("state") != "COMMITTED" or proof.get("contract") != contract:
        raise CheckpointError("DR_CHECKPOINT_COMMITTED_SET_MISSING")
    store.validate(proof)
    if proof["manifestSha256"] != manifest_sha256 or store.record(store.gc_key(contract["checkpointRef"])):
        raise CheckpointError("DR_CHECKPOINT_EXPIRED_OR_MISMATCHED")
    for disk in proof["records"]:
        store.backend.verify(contract, disk)
    return proof


def remember_verified_publication(store, result, context):
    if not context:
        return
    previous = store.record(VERIFIED_PUBLICATION_KEY) or {}
    if previous.get("cycleSequence", 0) > result["contract"]["checkpointSequence"]:
        return
    physical = result.get("reusedCheckpoint")
    contract = physical["contract"] if physical else result["contract"]
    store.record(VERIFIED_PUBLICATION_KEY, {
        "physicalContract": contract,
        "physicalDigest": physical["manifestSha256"] if physical else result["manifestSha256"],
        "cycleSequence": result["contract"]["checkpointSequence"],
        "cycleContract": result["contract"],
        "sourceShape": context["sourceShape"],
        "exportGeneration": context["exportGeneration"],
        "receipt": result if physical else None,
    })


def try_reuse_publication(store, contract, previous, context, disk_shape):
    latest = store.record(VERIFIED_PUBLICATION_KEY) or {}
    if not context or not previous or not latest:
        return None
    if latest.get("cycleContract") == contract and latest.get("receipt"):
        result = latest["receipt"]
        matching_physical_proof(store, result["reusedCheckpoint"]["contract"],
                                result["reusedCheckpoint"]["manifestSha256"])
        return result
    if (latest["cycleSequence"] + 1 != contract["checkpointSequence"]
            or latest["cycleContract"]["producerRunUuid"] != contract["producerRunUuid"]
            or latest["physicalContract"]["disks"] != contract["disks"]
            or latest["physicalDigest"] != previous.get("manifestSha256")
            or latest["physicalContract"] != previous.get("contract")
            or latest["sourceShape"] != context["sourceShape"]
            or latest["exportGeneration"] != context["exportGeneration"]):
        return None
    try:
        proof = matching_physical_proof(store, latest["physicalContract"], latest["physicalDigest"])
    except (CheckpointError, SnapshotOwnershipError, qcow.CheckpointError, OSError, ValueError, KeyError):
        return None
    shape_generation = (disk_shape or {}).get("generation")
    if proof.get("diskShapeGeneration") != shape_generation:
        return None
    reused = {"state": "COMMITTED", "contract": contract, "publication": "REUSED_VERIFIED",
              "reusedCheckpoint": {"contract": proof["contract"], "manifestSha256": proof["manifestSha256"]}}
    if shape_generation is not None:
        reused["diskShapeGeneration"] = shape_generation
    reused["manifestSha256"] = digest(reused)
    remember_verified_publication(store, reused, context)
    return reused


def verify_reused_publication(result):
    from dr_checkpoint_store import Store
    physical = result["reusedCheckpoint"]
    store = Store(result["contract"])
    with store.backend.storage_lock(result["contract"]):
        current = store.record(VERIFIED_PUBLICATION_KEY) or {}
        if current.get("receipt") != result:
            raise CheckpointError("DR_CHECKPOINT_REUSE_RECEIPT_STALE")
        matching_physical_proof(store, physical["contract"], physical["manifestSha256"])


def publish(request, directory, backend=None, *, nutanix_baseline=None, disk_shape=None,
            reuse=None, context=None):
    contract = identity(request)
    backend = backend or Backend()
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    key = digest(contract["checkpointRef"])
    manifest = directory / (key + ".json")
    with (backend.storage_lock(contract) if hasattr(backend, "storage_lock") else contextlib.nullcontext()), (directory / "publication.lock").open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if isinstance(backend, Backend):
            from dr_checkpoint_store import RetentionIndex, Store
            store = Store(contract)
            if store.record(store.gc_key(contract["checkpointRef"])):
                raise CheckpointError("DR_CHECKPOINT_EXPIRED")
        shape_generation = None
        if disk_shape is not None:
            from dr_disk_shape import target_validate
            target_validate(disk_shape, contract)
            shape_generation = disk_shape["generation"]
        result = backend.shared_manifest(contract)
        promote_baseline = False
        if nutanix_baseline is not None:
            from dr_nutanix_baseline import confirm_for_publication
            promote_baseline = confirm_for_publication(store, contract, nutanix_baseline, result)
        if result is None and isinstance(backend, Backend) and nutanix_baseline is None:
            reused = try_reuse_publication(store, contract, reuse, context, disk_shape)
            if reused:
                return reused
        if result is not None:
            proof = dict(result)
            supplied = proof.pop("manifestSha256", None)
            if supplied != digest(proof):
                raise CheckpointError("DR_CHECKPOINT_MANIFEST_INVALID: manifest digest mismatch")
            if result.get("contract") != contract or result.get("contractSha256") != digest(contract):
                raise CheckpointError("DR_CHECKPOINT_IDENTITY_MISMATCH: committed identity differs")
            if result.get("diskShapeGeneration") != shape_generation:
                raise CheckpointError("DR_CHECKPOINT_IDENTITY_MISMATCH: disk mapping generation differs")
            if len(result.get("records", [])) != len(contract["disks"]):
                raise CheckpointError("DR_CHECKPOINT_ARTIFACT_MISSING: incomplete committed set")
            for record in result["records"]:
                backend.verify(contract, record)
            if nutanix_baseline is not None and result.get("nutanixBaseline") != nutanix_baseline:
                raise CheckpointError("DR_NUTANIX_BASELINE_IDENTITY_MISMATCH")
            if promote_baseline:
                from dr_nutanix_baseline import commit_baseline
                commit_baseline(store, nutanix_baseline, result)
            return result
        records = []
        for disk in contract["disks"]:
            records.append(backend.prepare(contract, disk))
        for record in records:
            backend.verify(contract, record)
        backend.publish_file_set(contract, records)
        result = {"state": "COMMITTED", "createdEpoch": time.time(), "contract": contract, "contractSha256": digest(contract), "records": records}
        if nutanix_baseline is not None:
            result["nutanixBaseline"] = nutanix_baseline
        if shape_generation is not None:
            result["diskShapeGeneration"] = shape_generation
        result["manifestSha256"] = digest(result)
        if isinstance(backend, Backend):
            with RetentionIndex(store) as index, index.update(contract["checkpointRef"]):
                backend.shared_manifest(contract, result)
                # Backend writes RBD image metadata outside Store's in-process read cache.
                store.meta = None
            remember_verified_publication(store, result, context)
        else:
            backend.shared_manifest(contract, result)
        if promote_baseline:
            from dr_nutanix_baseline import commit_baseline
            commit_baseline(store, nutanix_baseline, result)
        atomic_json(manifest, result)
        # ACK loss after either rename is harmless: lookup uses immutable identity,
        # not this convenience pointer. Never use latest alone to authorize boot.
        atomic_json(directory / "latest.json", result)
        return result


def restore_file_backing(record):
    target = Path(record["canonicalLocator"][5:])
    # The writer fence protects the contents and the open descriptor protects
    # the backing identity recorded by the managed export.
    fd = os.open(target, os.O_WRONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        before = os.fstat(fd)
        if not stat.S_ISREG(before.st_mode):
            raise CheckpointError("DR_CHECKPOINT_DISK_INVALID: restore target is not a regular file")
        result = subprocess.run(
            ["cp", "--reflink=auto", "--sparse=always", "--no-target-directory",
             "--", record["checkpointPath"], f"/proc/self/fd/{fd}"],
            pass_fds=(fd,), capture_output=True, text=True, check=False)
        if result.returncode:
            raise CheckpointError(result.stderr.strip() or "checkpoint file copy failed")
        os.fsync(fd)
        after = target.lstat()
        if (before.st_dev, before.st_ino) != (after.st_dev, after.st_ino):
            raise CheckpointError("DR_CHECKPOINT_IDENTITY_MISMATCH: restore target changed")
    finally:
        os.close(fd)


def restore(request, directory, backend=None):
    """Target-only restore. The caller must fence/drain all target writers first."""
    contract = identity(request)
    backend = backend or Backend()
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    with (backend.storage_lock(contract) if hasattr(backend, "storage_lock") else contextlib.nullcontext()), (directory / "publication.lock").open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if isinstance(backend, Backend):
            from dr_checkpoint_store import Store
            store = Store(contract)
            if store.record(store.gc_key(contract["checkpointRef"])):
                raise CheckpointError("DR_CHECKPOINT_EXPIRED")
        result = backend.shared_manifest(contract)
        if result is None or result.get("contract") != contract:
            raise CheckpointError("DR_CHECKPOINT_COMMITTED_SET_MISSING")
        proof = dict(result)
        supplied = proof.pop("manifestSha256", None)
        if supplied != digest(proof):
            raise CheckpointError("DR_CHECKPOINT_MANIFEST_INVALID")
        if result.get("state") != "COMMITTED" or len(result.get("records", [])) != len(contract["disks"]):
            raise CheckpointError("DR_CHECKPOINT_COMMITTED_SET_MISSING")
        # Validate the complete set before touching the first mutable target disk.
        for record in result["records"]:
            backend.verify(contract, record)
            if record["provider"] == "FILE":
                qcow.ensure_source_quiescent(Path(record["canonicalLocator"][5:]))
            else:
                status = json.loads(command("rbd", "status", record["canonicalLocator"][4:], "--format", "json"))
                if status.get("watchers"):
                    raise CheckpointError("DR_CHECKPOINT_WRITER_NOT_DRAINED")
        if request.get("nutanixCutover") is True:
            if not isinstance(backend, Backend) or not result.get("nutanixBaseline"):
                raise CheckpointError("DR_NUTANIX_CUTOVER_EVIDENCE_MISSING")
            from dr_nutanix_baseline import fence_cutover
            fence_cutover(store, contract)
        journal = directory / "restore-in-progress.json"
        atomic_json(journal, {"checkpointRef": contract["checkpointRef"], "completed": []})
        completed = []
        for record in result["records"]:
            if record["provider"] == "RBD":
                command("rbd", "snap", "rollback", record["snapshot"])
            else:
                restore_file_backing(record)
            completed.append(record["device"])
            atomic_json(journal, {"checkpointRef": contract["checkpointRef"], "completed": completed})
        journal.unlink()
        qcow.fsync_path(directory)
        return dict(result, restoreState="RESTORED")


def request_from_map(plan, run, sequence, disk_map):
    disks = []
    for disk in disk_map.get("disks", []):
        path = str(disk.get("targetPath") or "")
        kind = disk.get("targetType")
        if kind == "rbd":
            if path.startswith("/dev/rbd/"):
                path = path[len("/dev/rbd/"):]
            elif path.startswith("rbd:"):
                path = path[4:]
            locator = "rbd:" + path
        elif kind == "file":
            locator = "file:" + path
        else:
            raise CheckpointError("DR_CHECKPOINT_DISK_INVALID: unsupported mapped target")
        item = dict(device=disk["device"], provider="RBD" if kind == "rbd" else "FILE",
                    canonicalLocator=locator)
        if kind == "file":
            item["storageRoot"] = str(Path(path).parent)
        disks.append(item)
    return identity(dict(planUuid=plan, producerRunUuid=run, checkpointSequence=int(sequence),
                         checkpointRef=f"ftctl:{plan}:{run}:{sequence}", disks=disks))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--restore", action="store_true")
    parser.add_argument("--request", required=True)
    parser.add_argument("--directory", required=True)
    args = parser.parse_args()
    try:
        request = json.loads(Path(args.request).read_text())
        if args.restore:
            result = restore(request, args.directory)
        else:
            result = publish(request.get("request", request), args.directory,
                             nutanix_baseline=request.get("nutanixBaseline"), disk_shape=request.get("diskShape"),
                             reuse=request.get("reuse"), context=request.get("publicationContext"))
        print(json.dumps(result, separators=(",", ":")))
    except (CheckpointError, SnapshotOwnershipError, qcow.CheckpointError, OSError,
            ValueError, KeyError, subprocess.SubprocessError) as exc:
        print(json.dumps({"errorCode": "DR_CHECKPOINT_PUBLICATION_FAILED", "errorMessage": str(exc)}))
        raise SystemExit(1)


if __name__ == "__main__":
    main()
