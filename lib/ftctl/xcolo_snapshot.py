# SPDX-License-Identifier: Apache-2.0
"""Create a recoverable set of guest disks using one QEMU backup transaction."""

import argparse
from contextlib import nullcontext
import json
import os
import shutil
from pathlib import Path
from xml.etree import ElementTree as ET
import re
import subprocess
import sys
import uuid
from xml.etree import ElementTree as ET
import time

from xcolo_incident import read_record, trusted_request, write_record
from xcolo_memory import MEMORY_NODE, memory_checkpoint, memory_writers, recovery_template, resume_after_capture, save_vmstate
from xcolo_shape import guest_shape
from xcolo_release import ReleaseError, command, named_nodes, process_identity, wait_for


def guest_fs(primary, command_name):
    request = json.dumps({"execute": "guest-fsfreeze-" + command_name})
    response = json.loads(primary.virsh("qemu-agent-command", primary.name, request, "--timeout", "5"))
    if "return" not in response:
        raise ReleaseError(f"guest filesystem {command_name} did not succeed")
    return response["return"]


def jobs(primary, names):
    return {job["id"]: job for job in primary.qmp("query-jobs") if job.get("id") in names}


def stop_jobs(primary, names):
    for name in names:
        job = jobs(primary, {name}).get(name)
        if job and job["status"] not in {"aborting", "concluded"}:
            try:
                primary.qmp("job-cancel", id=name)
            except ReleaseError:
                # Cancelling one member may concurrently abort the rest of the group.
                current = jobs(primary, {name}).get(name)
                if current and current["status"] not in {"aborting", "concluded"}:
                    raise
    wait_for(lambda: all(j["status"] == "concluded" for j in jobs(primary, names).values()),
             "snapshot backup cancellation was not confirmed", 15)
    for name in jobs(primary, names):
        primary.qmp("job-dismiss", id=name)


def release_targets(primary, targets):
    existing = named_nodes(primary)
    for name in targets:
        if name in existing:
            primary.qmp("blockdev-del", **{"node-name": name})


def capture(primary, plan, plan_path, target_root, request, resolve_writers, recovery_definition=None):
    if plan["operation"] != "snapshot" or plan["phase"] != "standalone":
        raise ReleaseError("snapshot work requires a verified standalone original")
    selected = request.get("disk_targets")
    freeze = request.get("quiesce_guest", False)
    if not isinstance(freeze, bool) or (selected is not None and (
            not isinstance(selected, list) or len(selected) != 1 or not isinstance(selected[0], str)
            or not re.fullmatch(r"[a-zA-Z0-9_-]{1,10}", selected[0]))):
        raise ReleaseError("invalid snapshot disk selection")
    include_memory = request.get("include_memory", False)
    if not isinstance(include_memory, bool) or include_memory and (selected is not None or freeze or recovery_definition is None):
        raise ReleaseError("memory capture requires all disks and a verified standalone definition")
    selection = {"disk_targets": selected, "quiesce_guest": freeze}
    if include_memory:
        selection["include_memory"] = True
    attempt = plan.get("disk_snapshot")
    if attempt and any(attempt.get(key) != value for key, value in selection.items()):
        raise ReleaseError("snapshot inputs changed for the same operation")
    if attempt and attempt["state"] == "ready":
        return plan
    if process_identity(primary) != plan["process"]:
        raise ReleaseError("the original process changed before snapshot")
    directory = target_root / plan["operation_id"]
    if target_root.is_symlink() or directory.is_symlink():
        raise ReleaseError("snapshot output directory is untrusted")
    token = plan["operation_id"].replace("-", "")[:16]
    names = {}
    if attempt:
        # An interrupted attempt owns only these QEMU jobs and fresh output files.
        names = attempt["names"]
        if attempt.get("resume_required"):
            resume_after_capture(primary, plan, plan_path)
        resolve_writers(idle=False)
        if attempt.get("thaw_required"):
            if guest_fs(primary, "status") == "frozen":
                guest_fs(primary, "thaw")
            if guest_fs(primary, "status") != "thawed":
                raise ReleaseError("the previous guest filesystem thaw is unconfirmed")
        stop_jobs(primary, {value["job"] for value in names.values()})
        release_targets(primary, [value["node"] for value in names.values()])
        if attempt.get("memory_job"):
            stop_jobs(primary, {attempt["memory_job"]})
            release_targets(primary, [MEMORY_NODE])
            (directory / "memory.qcow2").unlink(missing_ok=True)
        for target in names:
            (directory / f"{target}.qcow2").unlink(missing_ok=True)
    writers = resolve_writers()
    if selected is not None:
        if selected[0] not in writers:
            raise ReleaseError("snapshot target is absent from the standalone VM")
        writers = {selected[0]: writers[selected[0]]}
    checkpoint_abi = None
    if include_memory:
        checkpoint_abi = guest_shape(primary, recovery_definition)
        writers.update(memory_writers(primary, recovery_definition))
    names = {target: {"job": f"fts-{token}-{n}", "node": f"fts-target-{n}"}
             for n, target in enumerate(writers)}
    if set(v["node"] for v in names.values()) & named_nodes(primary).keys():
        raise ReleaseError("a snapshot destination node is already occupied")
    target_root.mkdir(mode=0o711, exist_ok=True)
    directory.mkdir(mode=0o711, exist_ok=attempt is not None)
    if any(path.stat().st_uid != 0 or path.stat().st_mode & 0o022 for path in (target_root, directory)):
        raise ReleaseError("snapshot output directory permissions are untrusted")
    # The QEMU process may open only its own data file, even if FTCTL has a private umask.
    target_root.chmod(0o711)
    directory.chmod(0o711)

    attempt = dict(selection, state="pending", names=names, thaw_required=False)
    if include_memory:
        attempt["memory_job"] = f"fts-ram-{token}"
    plan["disk_snapshot"] = attempt
    write_record(plan_path, plan)
    owner = Path(f"/proc/{plan['process']['pid']}").stat()
    actions = []
    for target, (source, size) in writers.items():
        path = directory / f"{target}.qcow2"
        if path.exists() or path.is_symlink():
            raise ReleaseError("snapshot destination already exists")
        command("qemu-img", "create", "-q", "-f", "qcow2", str(path), str(size))
        os.chmod(path, 0o600)
        os.chown(path, owner.st_uid, owner.st_gid)
        name = names[target]
        primary.qmp("blockdev-add", driver="qcow2", file={"driver": "file", "filename": str(path)},
                    **{"node-name": name["node"]})
        actions.append({"type": "blockdev-backup", "data": {
            "device": source, "target": name["node"], "job-id": name["job"], "sync": "full",
            "auto-finalize": True, "auto-dismiss": False,
            "on-source-error": "report", "on-target-error": "report"}})
    memory = None
    pause = memory_checkpoint(primary, plan, plan_path) if include_memory else nullcontext()
    with pause:
        try:
            if freeze:
                if guest_fs(primary, "status") != "thawed":
                    raise ReleaseError("guest filesystems were already frozen")
                attempt["thaw_required"] = True
                write_record(plan_path, plan)
                guest_fs(primary, "freeze")
            primary.qmp("transaction", actions=actions, properties={"completion-mode": "grouped"})
        finally:
            if attempt["thaw_required"]:
                if guest_fs(primary, "status") == "frozen":
                    guest_fs(primary, "thaw")
                if guest_fs(primary, "status") != "thawed":
                    raise ReleaseError("guest filesystem thaw is unconfirmed")
                attempt["thaw_required"] = False
                write_record(plan_path, plan)

        requested_jobs = {name["job"] for name in names.values()}

        def completed():
            current = jobs(primary, requested_jobs)
            if set(current) != requested_jobs:
                raise ReleaseError("a group snapshot job is missing")
            if any(job.get("error") for job in current.values()):
                raise ReleaseError("QEMU could not complete all snapshot disks")
            return all(job["status"] == "concluded" for job in current.values())

        wait_for(completed, "QEMU snapshot copy timed out", 600, interval=1)
        if include_memory:
            memory = save_vmstate(primary, directory, owner, names, attempt["memory_job"])

    stop_jobs(primary, requested_jobs)
    release_targets(primary, [name["node"] for name in names.values()])
    resolve_writers()
    result = {}
    for target, (_, size) in writers.items():
        path = directory / f"{target}.qcow2"
        image = json.loads(command("qemu-img", "info", "--output=json", str(path)))
        if image.get("format") != "qcow2" or image.get("virtual-size") != size or image.get("backing-filename"):
            raise ReleaseError("snapshot copy is not a standalone disk image")
        command("qemu-img", "check", "-q", str(path), timeout=120)
        with path.open("rb") as output:
            os.fsync(output.fileno())
        result[target] = {"path": str(path), "virtual_size": size, "format": "qcow2"}
    for parent in (directory, target_root):
        fd = os.open(parent, os.O_DIRECTORY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    captured_at = int(time.time())
    manifest = {"operation_id": plan["operation_id"], "source_vm_uuid": plan["vm_uuid"],
                "images": result, "captured_at": captured_at}
    if memory is not None:
        memory["nvram"] = result.pop("_nvram", None)
        memory["pause_ms"] = attempt.get("pause_ms")
        memory["vm_definition"] = ET.tostring(recovery_template(recovery_definition), encoding="unicode")
        memory["guest_abi"] = checkpoint_abi
        manifest["memory"] = memory
    write_record(directory / "manifest.json", manifest)
    plan["disk_snapshot"] = dict(selection, state="ready", images=result, captured_at=captured_at)
    if memory is not None:
        plan["disk_snapshot"]["memory"] = {key: value for key, value in memory.items() if key not in {"vm_definition", "guest_abi"}}
    return plan



def verify_restore_content(source, destination):
    # A valid qcow2 structure does not establish guest-visible equality.
    try:
        command("qemu-img", "compare", "-q", "-f", "qcow2", "-F", "qcow2",
                str(source), str(destination), timeout=600)
    except (ReleaseError, subprocess.TimeoutExpired) as error:
        raise ReleaseError("FT recovery copy failed logical content verification; do not import") from error


def restore(root, request):
    operation = str(uuid.UUID(request["snapshot_id"]))
    restore_id = str(uuid.UUID(request["restore_id"]))
    source_uuid = str(uuid.UUID(request["source_vm_uuid"]))
    target = request["disk_target"]
    if not re.fullmatch(r"[a-zA-Z0-9_-]{1,10}", target):
        raise ReleaseError("invalid recovery disk")
    directory = root / operation
    if root.is_symlink() or directory.is_symlink():
        raise ReleaseError("untrusted recovery snapshot directory")
    manifest_path = directory / "manifest.json"
    manifest = trusted_request(manifest_path)
    source = directory / f"{target}.qcow2"
    image = manifest.get("images", {}).get(target, {})
    if (manifest.get("operation_id") != operation or manifest.get("source_vm_uuid") != source_uuid
            or image.get("path") != str(source) or image.get("format") != "qcow2"
            or not source.is_file() or source.is_symlink()):
        raise ReleaseError("the requested recovery disk does not match the snapshot")
    pool_uuid = str(uuid.UUID(request["pool_uuid"]))
    storage = ET.fromstring(command("virsh", "-c", "qemu:///system", "pool-dumpxml", pool_uuid))
    if storage.findtext("uuid") != pool_uuid or storage.get("type") not in {"dir", "fs", "netfs"}:
        raise ReleaseError("the selected recovery pool is not a file-based libvirt storage pool")
    path = Path(storage.findtext("target/path") or "")
    if not path.is_absolute() or not path.is_dir():
        raise ReleaseError("the selected recovery storage path is unavailable")
    pool = path.resolve(strict=True)
    if pool == root.resolve() or root.resolve() in pool.parents:
        raise ReleaseError("recovery output cannot overwrite the snapshot archive")
    destination = pool / f"{restore_id}.qcow2"
    receipt = directory / f"restore-{restore_id}.json"
    if receipt.is_symlink() or destination.is_symlink():
        raise ReleaseError("untrusted recovery destination")
    record = {"snapshot_id": operation, "restore_id": restore_id, "disk_target": target,
              "pool_uuid": pool_uuid, "path": str(destination), "virtual_size": image["virtual_size"], "format": "qcow2"}
    allocation = request.get("allocation_policy")
    if allocation is not None:
        if allocation not in ("falloc", "off"):
            raise ReleaseError("unsupported recovery allocation policy")
        record["allocation_policy"] = allocation
    existing = read_record(receipt)
    if existing and (existing.get("allocation_policy") != allocation or
                     any(existing.get(key) != value for key, value in record.items())):
        raise ReleaseError("the recovery request already targets another disk or storage")
    if destination.exists():
        if not existing or not destination.is_file():
            raise ReleaseError("the recovery destination is already in use")
        verify_restore_content(source, destination)
        if existing.get("state") == "completed":
            return dict(existing, result="ok")
    else:
        options = []
        if allocation == "falloc":
            # GFS2 sparse zeroing is not reliable on all Europa hosts. Write
            # every guest sector, including zero runs in partially used clusters.
            size = int(image["virtual_size"])
            if size <= 0 or shutil.disk_usage(pool).free < size + max(64 << 20, size // 100):
                raise ReleaseError("insufficient space for fully written FT recovery image")
            options = ["-S", "0", "-o", "preallocation=falloc"]
        write_record(receipt, dict(record, state="pending"))
        import tempfile
        fd, filename = tempfile.mkstemp(prefix=".ft-recovery-", suffix=".qcow2", dir=pool)
        os.close(fd)
        temporary = Path(filename)
        try:
            command("qemu-img", "convert", "-q", "-f", "qcow2", "-O", "qcow2", *options,
                    str(source), str(temporary), timeout=600)
            command("qemu-img", "check", "-q", str(temporary), timeout=120)
            owner = source.stat()
            os.chown(temporary, owner.st_uid, owner.st_gid)
            with temporary.open("rb") as output:
                os.fsync(output.fileno())
            verify_restore_content(source, temporary)
            os.link(temporary, destination)
            parent = os.open(pool, os.O_DIRECTORY)
            try:
                os.fsync(parent)
            finally:
                os.close(parent)
        finally:
            temporary.unlink(missing_ok=True)
    result = dict(record, state="completed", content_verified=True)
    write_record(receipt, result)
    return dict(result, result="ok")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("root", type=Path)
    parser.add_argument("request", type=Path)
    args = parser.parse_args()
    try:
        print(json.dumps(restore(args.root, trusted_request(args.request))))
    except (ReleaseError, ValueError, KeyError, TypeError, OSError, ET.ParseError, subprocess.TimeoutExpired) as error:
        print(json.dumps({"result": "fail", "reason": str(error)}))
        sys.exit(1)
