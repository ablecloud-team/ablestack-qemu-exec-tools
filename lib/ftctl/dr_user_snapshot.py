#!/usr/bin/env python3
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements. See the NOTICE file
# distributed with this work for additional information.
"""Verify the active source and its baseline before Cloud admits a normal snapshot."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys

from dr_rbd_snapshot import RbdSnapshot, metadata_key, SnapshotOwnershipError
from dr_source_migration import MigrationError, file_identity, filename, mapped_rbd_disk, matches_rbd, rbd_identity, run
from qcow2_bitmap_backup import BackupError, QmpClient


CONTRACT = "dr-user-snapshot-v1"


class SnapshotDenied(ValueError):
    def __init__(self, code, message, *, retryable=False, evidence=None):
        super().__init__(message)
        self.code = code
        self.retryable = retryable
        self.evidence = evidence or {}


def require(result, code, message, *, retryable=False):
    if not result:
        raise SnapshotDenied(code, message, retryable=retryable)


def read_runtime(path):
    return dict(line.split("=", 1) for line in Path(path).read_text().splitlines() if "=" in line)


def classify(request, profile, status, disks, checkpoint_dir, client, rbd=None, *, publication_pending=False):
    rbd = RbdSnapshot() if rbd is None else rbd
    require(profile.get("planUuid") == request["planUuid"]
            and profile.get("source", {}).get("externalRef") == request["sourceVmUuid"]
            and profile["source"].get("instanceName") == request["sourceInstanceName"]
            and status.get("active_side") != "TARGET",
            "DR_USER_SNAPSHOT_AUTHORITY_CHANGED", "The source profile no longer belongs to this Plan and VM")
    generation = status.get("cloud_authority_generation")
    require(not generation or generation == str(request["authorityGeneration"]),
            "DR_USER_SNAPSHOT_AUTHORITY_CHANGED", "The source authority generation changed")
    require(status.get("latest_completed_checkpoint_ref") == request["checkpointRef"]
            and status.get("latest_completed_checkpoint_state") == "READY",
            "DR_USER_SNAPSHOT_BASELINE_CHANGED", "The source does not hold this READY checkpoint", retryable=True)
    require(status.get("cycle_state") == "IDLE" and not publication_pending, "DR_USER_SNAPSHOT_WORKER_BUSY",
            "Replication is transferring or publishing a newer checkpoint", retryable=True)
    require(not client.execute("query-block-jobs") and not client.execute("query-jobs"),
            "DR_USER_SNAPSHOT_BLOCK_JOB_ACTIVE", "A QEMU block job is active", retryable=True)
    require(client.execute("query-migrate").get("status") in {None, "none", "completed", "failed", "cancelled"},
            "DR_USER_SNAPSHOT_BLOCK_JOB_ACTIVE", "A QEMU migration is active", retryable=True)
    leaves = {entry.get("inserted", {}).get("node-name")
              for entry in client.execute("query-block") if entry.get("inserted") and not entry["inserted"].get("ro")}
    nodes = [node for node in client.execute("query-named-block-nodes")
             if node.get("node-name") in leaves and node.get("active") is True and not node.get("ro")]
    if request["kind"] != "VOLUME":
        evidence = {"volumes": []}
        for disk in disks:
            active = next((n for n in nodes if filename(n) == disk.get("sourcePath")), None)
            if disk.get("sourceType") == "file" and active:
                entry = file_identity(active, disk, request["planUuid"])
                entry["nodeName"] = active["node-name"]
                evidence["volumes"].append({"device": disk["device"], **entry})
        raise SnapshotDenied("DR_USER_SNAPSHOT_GRAPH_UNSUPPORTED",
                             "Protected VM snapshots that change the block graph or memory state are blocked",
                             evidence=evidence)

    disk = mapped_rbd_disk(disks, request.get("device"))
    require(disk is not None and disk.get("sourceType") == "rbd" and disk.get("sourceFormat") == "raw",
            "DR_USER_SNAPSHOT_STORAGE_UNSUPPORTED", "The protected volume must use RBD RAW")
    matching = [node for node in nodes if matches_rbd(filename(node), disk["sourcePath"])]
    require(len(matching) == 1 and matching[0].get("image", {}).get("virtual-size") == disk.get("sizeBytes"),
            "DR_USER_SNAPSHOT_VOLUME_CHANGED", "The active volume identity or size changed")
    device_key = re.sub(r"[^a-zA-Z0-9._-]", "_", disk["device"])
    baseline_path = checkpoint_dir / f"baseline-{device_key}.snap"
    require(baseline_path.is_file(), "DR_USER_SNAPSHOT_BASELINE_CHANGED",
            "The replication disk has no recorded source baseline", retryable=True)
    baseline = baseline_path.read_text().splitlines()[0]
    point = rbd_identity(disk, baseline)
    name = request.get("snapshotName")
    if request["operation"] == "REVERT":
        raise SnapshotDenied("DR_USER_SNAPSHOT_REVERT_BLOCKED",
                             "Reverting a protected disk would invalidate the replication baseline")
    if request["operation"] == "DELETE":
        require(name is not None, "DR_USER_SNAPSHOT_CONTRACT_INVALID", "A storage snapshot name is required for deletion")
    metadata = rbd.metadata(point["image"])
    if metadata_key(baseline) in metadata:
        receipt = rbd.read(point["image"], baseline, {"version": 1, "planUuid": request["planUuid"],
                                                     "device": disk["device"], "role": "source"})
        require(receipt.get("checkpointRef") == request["checkpointRef"],
                "DR_USER_SNAPSHOT_BASELINE_CHANGED", "The source baseline has not been acknowledged at this checkpoint",
                retryable=True)
        require(all(receipt.get(key) == value for key, value in point.items()),
                "DR_USER_SNAPSHOT_BASELINE_CHANGED", "The source baseline no longer matches its ownership record")
    if name:
        require(bool(re.fullmatch(r"[A-Za-z0-9_.:-]+", name)) and not name.startswith("-"),
                "DR_USER_SNAPSHOT_CONTRACT_INVALID", "The storage snapshot name is invalid")
        if rbd.find(point["image"], name) is not None:
            owned = (name == baseline or metadata_key(name) in metadata
                     or str(metadata.get(name, "")).startswith("ftctl:"))
            require(not owned, "DR_USER_SNAPSHOT_DR_OWNED", "The snapshot belongs to a DR plan or has unresolved ownership")
            require(request["operation"] != "CREATE", "DR_USER_SNAPSHOT_NAME_OCCUPIED", "The storage snapshot name already exists")
    require(not client.execute("query-block-jobs") and not client.execute("query-jobs"),
            "DR_USER_SNAPSHOT_BLOCK_JOB_ACTIVE", "A QEMU block job started during inspection", retryable=True)
    return {"provider": "RBD", "device": request["device"], "baseline": point, "checkpointRef": request["checkpointRef"],
            "snapshotOwner": "USER_OR_UNASSIGNED"}


def main():
    plan, operation_id, request_path, profile_path, status_path, disk_map_path, pending_path = sys.argv[1:]
    response = {"contractVersion": CONTRACT, "planUuid": plan, "runUuid": operation_id,
                "result": "error", "ready": False, "retryable": False}
    try:
        request = json.loads(Path(request_path).read_text())
        require(request.get("contractVersion") == CONTRACT and request.get("planUuid") == plan
                and request.get("runUuid") == operation_id
                and isinstance(request.get("sourceVmUuid"), str)
                and bool(re.fullmatch(r"i-[0-9]+-[0-9]+-VM", str(request.get("sourceInstanceName", ""))))
                and type(request.get("authorityGeneration")) is int and request["authorityGeneration"] >= 0
                and str(request.get("checkpointRef", "")).startswith(f"ftctl:{plan}:")
                and request.get("kind") in ("VOLUME", "VM_DISK", "VM_MEMORY")
                and request.get("operation") in ("CREATE", "DELETE", "REVERT"),
                "DR_USER_SNAPSHOT_CONTRACT_INVALID", "The snapshot request is incomplete")
        profile = json.loads(Path(profile_path).read_text())
        status = read_runtime(status_path)
        mapping = json.loads(Path(disk_map_path).read_text())
        require(mapping.get("planUuid") == plan
                and mapping.get("source", {}).get("externalRef") == request["sourceVmUuid"],
                "DR_USER_SNAPSHOT_AUTHORITY_CHANGED", "The current replication map belongs to another Plan or VM")
        uri = os.environ.get("FTCTL_PROFILE_PRIMARY_URI", "qemu:///system")
        domain = request["sourceInstanceName"]
        require(run("virsh", "-c", uri, "domuuid", domain).lower() == request["sourceVmUuid"].lower(),
                "DR_USER_SNAPSHOT_VM_MISMATCH", "The host domain does not belong to the protected VM")
        evidence = classify(request, profile, status, mapping["disks"], Path(disk_map_path).parent / "checkpoints",
                            QmpClient(domain, uri=uri, timeout=12), publication_pending=Path(pending_path).exists())
        require(not Path(pending_path).exists(), "DR_USER_SNAPSHOT_WORKER_BUSY",
                "A newer checkpoint started publishing during inspection", retryable=True)
        updated = read_runtime(status_path)
        require(all(updated.get(k) == status.get(k) for k in
                    ("active_side", "cloud_authority_generation", "cycle_state", "latest_completed_checkpoint_ref")),
                "DR_USER_SNAPSHOT_AUTHORITY_CHANGED", "The owner or checkpoint changed during inspection", retryable=True)
        response.update(result="ok", ready=True, evidence=evidence)
    except SnapshotDenied as exc:
        response.update(error_code=exc.code, message=str(exc), retryable=exc.retryable, evidence=exc.evidence)
    except (BackupError, MigrationError, SnapshotOwnershipError, ValueError, IndexError, KeyError, OSError, subprocess.SubprocessError) as exc:
        response.update(error_code="DR_USER_SNAPSHOT_EVIDENCE_UNAVAILABLE", message=str(exc)[:300])
    print(json.dumps(response, separators=(",", ":")))
    return 0 if response["ready"] else 123


if __name__ == "__main__":
    sys.exit(main())
