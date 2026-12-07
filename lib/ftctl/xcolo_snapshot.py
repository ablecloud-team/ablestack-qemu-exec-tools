# SPDX-License-Identifier: Apache-2.0
"""Create a recoverable set of guest disks using one QEMU backup transaction."""

import json
import os
from pathlib import Path
import re
import time

from xcolo_incident import write_record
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


def capture(primary, plan, plan_path, target_root, request, resolve_writers):
    if plan["operation"] != "snapshot" or plan["phase"] != "standalone":
        raise ReleaseError("snapshot work requires a verified standalone original")
    selected = request.get("disk_targets")
    freeze = request.get("quiesce_guest", False)
    if not isinstance(freeze, bool) or (selected is not None and (
            not isinstance(selected, list) or len(selected) != 1 or not isinstance(selected[0], str)
            or not re.fullmatch(r"[a-zA-Z0-9_-]{1,10}", selected[0]))):
        raise ReleaseError("invalid snapshot disk selection")
    selection = {"disk_targets": selected, "quiesce_guest": freeze}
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
        resolve_writers(idle=False)
        if attempt.get("thaw_required"):
            if guest_fs(primary, "status") == "frozen":
                guest_fs(primary, "thaw")
            if guest_fs(primary, "status") != "thawed":
                raise ReleaseError("the previous guest filesystem thaw is unconfirmed")
        stop_jobs(primary, {value["job"] for value in names.values()})
        release_targets(primary, [value["node"] for value in names.values()])
        for target in names:
            (directory / f"{target}.qcow2").unlink(missing_ok=True)
    writers = resolve_writers()
    if selected is not None:
        if selected[0] not in writers:
            raise ReleaseError("snapshot target is absent from the standalone VM")
        writers = {selected[0]: writers[selected[0]]}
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
    plan["disk_snapshot"] = attempt
    write_record(plan_path, plan)
    owner = Path(f"/proc/{plan['process']['pid']}").stat()
    actions = []
    try:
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
    plan["disk_snapshot"] = dict(selection, state="ready", images=result, captured_at=int(time.time()))
    return plan
