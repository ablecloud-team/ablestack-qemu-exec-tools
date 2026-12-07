#!/usr/bin/env python3
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements. See the NOTICE file
# distributed with this work for additional information.
"""Validate live VM and incremental baseline identity across a host move."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys

from qcow2_bitmap_backup import BackupError, QmpClient, bitmap_details, resolve_source_node


COMMAND = "dr-source-migration-check"
CONTRACT = "dr-source-migration-v1"
PHASES = {"QUIESCE", "DRAINED", "CAPTURE", "VERIFY", "RETIRE", "ABORT"}


class MigrationError(ValueError):
    def __init__(self, code, message, retryable=False):
        super().__init__(message)
        self.code = code
        self.retryable = retryable


def require(condition, message, code="DR_MIGRATION_CONTRACT_INVALID", retryable=False):
    if not condition:
        raise MigrationError(code, message, retryable)


def run(*args, input_text=None):
    return subprocess.run(args, input=input_text, check=True, capture_output=True,
                          text=True, timeout=12).stdout.strip()


def read_request(path, plan, attempt):
    request = json.loads(Path(path).read_text(encoding="utf-8"))
    require(isinstance(request, dict), "A migration request object is required")
    require(request.get("contractVersion") == CONTRACT and request.get("planUuid") == plan
            and request.get("runUuid") == attempt, "Plan, Run, and migration contract must match")
    require(request.get("phase") in PHASES, "Migration phase is invalid")
    require(re.fullmatch(r"[A-Fa-f0-9-]{36}", str(request.get("sourceVmUuid", "")))
            and re.fullmatch(r"i-[0-9]+-[0-9]+-VM", str(request.get("sourceInstanceName", ""))),
            "A Cloud VM UUID and KVM domain name are required")
    epoch = request.get("authorityGeneration")
    require(type(epoch) is int and epoch >= 0, "A Cloud authority generation is required")
    checkpoint = request.get("checkpointRef", "")
    require(isinstance(checkpoint, str) and checkpoint.startswith(f"ftctl:{plan}:"),
            "A durable checkpoint for this plan is required")
    disks = request.get("disks")
    require(isinstance(disks, list) and disks and len(disks) <= 64,
            "At least one protected disk is required")
    identities = set()
    for disk in disks:
        require(isinstance(disk, dict), "A migration disk mapping must be an object")
        device = disk.get("device")
        path_value = disk.get("sourcePath")
        size = disk.get("sizeBytes")
        require(isinstance(device, str) and re.fullmatch(r"[A-Za-z0-9_./:-]+", device) and device not in identities
                and isinstance(path_value, str) and path_value
                and type(size) is int and size > 0, "Protected disk identity, path, and size are required")
        require(disk.get("sourceType") in {"rbd", "file"}, "This source storage type cannot be migrated")
        require(disk["sourceType"] == "rbd" and rbd_spec(path_value) is not None
                or disk["sourceType"] == "file" and os.path.isabs(path_value), "Source disk path is invalid")
        identities.add(device)
    return request


def rbd_spec(path):
    if not isinstance(path, str):
        return None
    for prefix in ("rbd:", "/dev/rbd/"):
        if path.startswith(prefix):
            image = path[len(prefix):].split(":", 1)[0]
            if re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", image):
                return image
    return None


def mapped_rbd_disk(disks, locator, size=None):
    image = rbd_spec(locator)
    if image is None:
        return None
    matching = [disk for disk in disks if disk.get("sourceType") == "rbd"
                and rbd_spec(disk.get("sourcePath")) == image
                and (size is None or disk.get("sizeBytes") == size)]
    if len(matching) != 1:
        return None
    key = matching[0].get("device")
    return matching[0] if isinstance(key, str) and re.fullmatch(r"[A-Za-z0-9_./:-]+", key) else None


def rbd_baseline_devices(request, mapping):
    require(mapping["planUuid"] == request["planUuid"]
            and mapping["source"]["externalRef"] == request["sourceVmUuid"],
            "The current replication map belongs to another plan or source VM",
            "DR_MIGRATION_DISK_MISMATCH")
    result = {}
    for disk in request["disks"]:
        if disk["sourceType"] != "rbd":
            continue
        mapped = mapped_rbd_disk(mapping["disks"], disk["sourcePath"], disk["sizeBytes"])
        require(mapped is not None, "The live RBD image does not have exactly one current replication mapping",
                "DR_MIGRATION_DISK_MISMATCH")
        require(mapped["device"] not in result.values(), "The replication device key is repeated",
                "DR_MIGRATION_DISK_MISMATCH")
        result[disk["device"]] = mapped["device"]
    return result


def matches_rbd(node_path, source_path):
    image = rbd_spec(source_path)
    if image is None:
        return False
    if rbd_spec(node_path) == image:
        return True
    if re.fullmatch(r"/dev/rbd[0-9]+", node_path):
        alias = Path("/dev/rbd") / image
        return alias.exists() and alias.resolve() == Path(node_path).resolve()
    return False


def filename(node):
    return (node.get("image") or {}).get("filename") or node.get("file", "")


def file_identity(node, disk, plan):
    path = disk["sourcePath"]
    canonical = Path(path).resolve(strict=True)
    filesystem, fsid = run("findmnt", "-n", "-T", str(canonical), "-o", "FSTYPE,UUID").split()
    require(filesystem == "gfs2" and fsid, "Shared GFS2 file identity could not be verified",
            "DR_MIGRATION_DISK_MISMATCH")
    checksum = run("cksum", input_text=f"{plan}:{disk['device']}").split()[0]
    safe_device = re.sub(r"[^A-Za-z0-9._-]", "_", disk["device"])
    name = f"ftctl-dr-{checksum}-{safe_device}"
    bitmap = bitmap_details(node, name)
    require(bitmap and bitmap.get("persistent") is True and bitmap.get("recording") is True
            and not bitmap.get("busy") and not bitmap.get("inconsistent")
            and type(bitmap.get("granularity")) is int and bitmap["granularity"] > 0,
            "The protected disk has no usable persistent DR bitmap", "DR_MIGRATION_RESEED_REQUIRED")
    return {"path": str(canonical), "filesystemUuid": fsid, "inode": canonical.stat().st_ino,
            "bitmap": name, "granularity": bitmap["granularity"]}


def rbd_identity(disk, snapshot):
    require(isinstance(snapshot, str) and snapshot, "A recorded DR baseline snapshot is required",
            "DR_MIGRATION_RESEED_REQUIRED")
    image = rbd_spec(disk["sourcePath"])
    info = json.loads(run("rbd", "info", "--format", "json", image))
    require(info.get("id") and info.get("size") == disk["sizeBytes"],
            "RBD image identity or capacity changed", "DR_MIGRATION_DISK_MISMATCH")
    snapshots = json.loads(run("rbd", "snap", "ls", "--format", "json", image))
    found = next((item for item in snapshots if item.get("name") == snapshot), None)
    require(found and type(found.get("id")) is int,
            "The recorded DR baseline snapshot is missing", "DR_MIGRATION_RESEED_REQUIRED")
    return {"image": image, "imageId": info["id"], "snapshot": snapshot,
            "snapshotId": found["id"], "clusterFsid": run("ceph", "fsid")}


def capture(request, worker, client=None):
    require(worker.get("planUuid") == request["planUuid"]
            and worker.get("runUuid") == request["runUuid"]
            and worker.get("sourceVmUuid") == request["sourceVmUuid"]
            and worker.get("sourceInstanceName") == request["sourceInstanceName"]
            and worker.get("authorityGeneration") == request["authorityGeneration"]
            and worker.get("checkpointRef") == request["checkpointRef"]
            and type(worker.get("controlGeneration")) is int,
            "The drained worker receipt does not match this migration")
    domain = request["sourceInstanceName"]
    uri = os.environ.get("FTCTL_PROFILE_PRIMARY_URI", "qemu:///system")
    if client is None:
        domain_uuid = run("virsh", "-c", uri, "domuuid", domain)
        require(domain_uuid.lower() == request["sourceVmUuid"].lower(),
                "The active KVM domain does not belong to the protected VM", "DR_MIGRATION_VM_MISMATCH")
        client = QmpClient(domain, uri=uri, timeout=12)
    require(client.execute("query-status").get("running") is True, "The source VM is not active on this host",
            "DR_MIGRATION_VM_UNAVAILABLE", True)
    migration = client.execute("query-migrate")
    require(migration.get("status") in {None, "none", "completed", "failed", "cancelled"},
            "A QEMU migration is already active", "DR_MIGRATION_VM_BUSY", True)
    require(not client.execute("query-block-jobs") and not client.execute("query-jobs"),
            "A QEMU block job is active", "DR_MIGRATION_BLOCK_JOB_ACTIVE", True)
    attachments = [entry.get("inserted") for entry in client.execute("query-block")]
    writable = {entry.get("node-name") for entry in attachments if entry and not entry.get("ro")}
    nodes = [node for node in client.execute("query-named-block-nodes")
             if node.get("node-name") in writable and node.get("active") is True and not node.get("ro")]
    require(len(nodes) == len(writable) == len(request["disks"]), "The writable disk inventory has changed",
            "DR_MIGRATION_DISK_MISMATCH")

    disks = {}
    for disk in request["disks"]:
        device = disk["device"]
        path_value = disk["sourcePath"]
        if disk["sourceType"] == "rbd":
            matching = [node for node in nodes if matches_rbd(filename(node), path_value)]
            require(len(matching) == 1, "The protected RBD image is not the active disk",
                    "DR_MIGRATION_DISK_MISMATCH")
            node = matching[0]
            identity = rbd_identity(disk, worker.get("rbdBaselines", {}).get(device))
            baseline_device = (worker.get("rbdBaselineDevices") or {}).get(device)
            if baseline_device is not None:
                require(isinstance(baseline_device, str) and re.fullmatch(r"[A-Za-z0-9_./:-]+", baseline_device),
                        "The replication device key is invalid", "DR_MIGRATION_DISK_MISMATCH")
                identity["baselineDevice"] = baseline_device
        else:
            try:
                node = resolve_source_node(nodes, path_value)
            except BackupError as exc:
                raise MigrationError("DR_MIGRATION_DISK_MISMATCH",
                                     "The protected qcow2 image is not the active disk") from exc
            identity = file_identity(node, disk, request["planUuid"])
        require(node.get("image", {}).get("virtual-size") == disk["sizeBytes"],
                "The active disk capacity changed", "DR_MIGRATION_DISK_MISMATCH")
        require(node["node-name"] in writable, "A protected disk mapping was repeated",
                "DR_MIGRATION_DISK_MISMATCH")
        writable.remove(node["node-name"])
        disks[device] = {"sourceType": disk["sourceType"], "sizeBytes": disk["sizeBytes"], **identity}
    require(not client.execute("query-block-jobs") and not client.execute("query-jobs"),
            "A QEMU block job started during inspection", "DR_MIGRATION_BLOCK_JOB_ACTIVE", True)
    return disks


def output(plan, attempt, phase, *, evidence=None, error=None):
    value = {"command": COMMAND, "schemaVersion": 1, "contractVersion": CONTRACT,
             "planUuid": plan, "runUuid": attempt, "phase": phase, "result": "error" if error else "ok",
             "ready": error is None, "retryable": bool(error and error.retryable)}
    if error:
        value.update(error_code=error.code, message=str(error))
    else:
        value["evidence"] = evidence
    print(json.dumps(value, separators=(",", ":")))


def main():
    plan, attempt, path = sys.argv[1:4]
    phase = ""
    try:
        request = read_request(path, plan, attempt)
        phase = request["phase"]
        if len(sys.argv) > 4:
            if sys.argv[4] == "validate":
                return 0
            if sys.argv[4] == "rbd-baseline-devices":
                mapping = json.loads(Path(sys.argv[5]).read_text())
                print(json.dumps(rbd_baseline_devices(request, mapping), separators=(",", ":")))
                return 0
        require(phase in {"CAPTURE", "VERIFY"}, "This phase must run on the replication worker")
        worker = request.get("worker")
        require(isinstance(worker, dict), "A drained worker receipt is required")
        disks = capture(request, worker)
        if phase == "VERIFY":
            require(request.get("before") == disks, "The active disk or its DR baseline changed during migration",
                    "DR_MIGRATION_RESEED_REQUIRED")
        output(plan, attempt, phase, evidence={"worker": worker, "disks": disks})
    except (MigrationError, BackupError, OSError, subprocess.SubprocessError, ValueError, TypeError, KeyError) as exc:
        error = exc if isinstance(exc, MigrationError) else MigrationError(
            "DR_MIGRATION_EVIDENCE_UNAVAILABLE", "The host could not verify live migration evidence", True)
        output(plan, attempt, phase, error=error)
        return 79
    return 0


if __name__ == "__main__":
    sys.exit(main())
