# SPDX-License-Identifier: Apache-2.0
"""Capture a paused standalone guest's RAM into an independent qcow2 state file."""

from contextlib import contextmanager
import argparse
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import uuid
import time
from xml.etree import ElementTree as ET

from xcolo_incident import trusted_request, write_record
from xcolo_release import LiveDomain, ReleaseError, command, process_identity, wait_for
from xcolo_shape import guest_shape


MEMORY_NODE = "fts-memory-state"
MEMORY_TAG = "mold-ft-memory"


def memory_writers(primary, definition):
    firmware = ET.fromstring(definition)
    devices = firmware.find("devices")
    if devices is None or devices.find("hostdev") is not None or devices.find("filesystem") is not None:
        raise ReleaseError("memory capture requires migratable guest devices")
    entries = {node.get("qdev"): node.get("inserted") or {} for node in primary.qmp("query-block")}
    flash = entries.get("/machine/system.flash1")
    loader = firmware.find("os/loader")
    if loader is None and not flash:
        return {}
    nvram = firmware.find("os/nvram")
    if (loader is None or loader.get("type") != "pflash" or loader.get("secure") == "yes"
            or loader.get("format") != "qcow2" or nvram is None or nvram.get("format") != "qcow2" or not flash
            or flash.get("drv") != "qcow2" or flash.get("ro") or not flash.get("node-name")):
        raise ReleaseError("memory capture requires verified qcow2 EFI Non Secure Boot firmware and NVRAM")
    image = flash.get("image", {})
    size = image.get("virtual-size")
    if not isinstance(size, int) or size <= 0 or image.get("filename") != nvram.text:
        raise ReleaseError("the active writable EFI NVRAM is not the approved device")
    return {"_nvram": (flash["node-name"], size)}


def resume_after_capture(primary, plan, plan_path):
    attempt = plan["disk_snapshot"]
    if not attempt.get("resume_required"):
        return
    status = primary.qmp("query-status").get("status")
    if status == "paused":
        primary.qmp("cont")
        wait_for(lambda: primary.qmp("query-status").get("status") == "running",
                 "could not confirm source resume after the memory capture", 20, interval=0.5)
    elif status != "running":
        raise ReleaseError("the source is no longer in a recoverable snapshot pause")
    attempt["resume_required"] = False
    write_record(plan_path, plan)


@contextmanager
def memory_checkpoint(primary, plan, plan_path):
    def interrupted(_, __):
        raise ReleaseError("memory snapshot worker was interrupted")

    previous = signal.signal(signal.SIGTERM, interrupted)
    try:
        start = time.monotonic()
        plan["disk_snapshot"]["resume_required"] = True
        write_record(plan_path, plan)
        primary.pause()
        if primary.qmp("query-status").get("status") != "paused":
            raise ReleaseError("could not confirm the source CPU pause")
        yield
        plan["disk_snapshot"]["pause_ms"] = round((time.monotonic() - start) * 1000)
    finally:
        try:
            resume_after_capture(primary, plan, plan_path)
        finally:
            signal.signal(signal.SIGTERM, previous)


def save_vmstate(primary, directory, owner, names, job_id):
    memory = directory / "memory.qcow2"
    if memory.exists() or memory.is_symlink():
        raise ReleaseError("memory output already exists")
    command("qemu-img", "create", "-q", "-f", "qcow2", str(memory), "1M")
    os.chmod(memory, 0o600)
    os.chown(memory, owner.st_uid, owner.st_gid)
    primary.qmp("blockdev-add", driver="qcow2", file={"driver": "file", "filename": str(memory)},
                **{"node-name": MEMORY_NODE})
    primary.qmp("snapshot-save", tag=MEMORY_TAG, vmstate=MEMORY_NODE,
                devices=[MEMORY_NODE, *(name["node"] for name in names.values())], **{"job-id": job_id})

    def complete():
        job = next((item for item in primary.qmp("query-jobs") if item.get("id") == job_id), None)
        if job is None:
            raise ReleaseError("the memory snapshot job is missing")
        if job.get("error"):
            raise ReleaseError("QEMU could not capture the guest RAM and device state")
        return job["status"] == "concluded"

    wait_for(complete, "QEMU memory capture timed out", 90, interval=0.25)
    primary.qmp("job-dismiss", id=job_id)
    primary.qmp("blockdev-del", **{"node-name": MEMORY_NODE})
    with memory.open("rb") as output:
        os.fsync(output.fileno())
    return {"path": str(memory), "tag": MEMORY_TAG, "bytes": memory.stat().st_size}



def verify_isolation(domain, definition):
    for nic in definition.findall("devices/interface"):
        source = nic.find("source")
        if nic.get("type") != "network" or source is None or not source.get("network", "").startswith("ft-isolated-"):
            raise ReleaseError("memory recovery requires an isolated guest network")
        config = ET.fromstring(domain.virsh("net-dumpxml", source.get("network")))
        if config.find("forward") is not None or config.find("ip") is not None:
            raise ReleaseError("a recovery network cannot have forwarding or a host IP")


def restore_checkpoint(root, domain, request):
    op_id = str(uuid.UUID(request["snapshot_id"]))
    vm_id = str(uuid.UUID(request["destination_vm_uuid"]))
    directory = root / op_id
    if root.is_symlink() or directory.is_symlink():
        raise ReleaseError("untrusted memory recovery snapshot")
    manifest = trusted_request(directory / "manifest.json")
    memory = manifest.get("memory")
    if (manifest.get("operation_id") != op_id or not memory or
            manifest.get("source_vm_uuid") != str(uuid.UUID(request["source_vm_uuid"])) or domain.uuid() != vm_id
            or vm_id == manifest.get("source_vm_uuid")):
        raise ReleaseError("the memory artifact does not match the authorised recovery")
    identity = process_identity(domain)
    if domain.qmp("query-status").get("status") not in {"paused", "prelaunch"}:
        raise ReleaseError("memory recovery requires a paused isolated VM")
    definition = ET.fromstring(domain.virsh("dumpxml", domain.name))
    verify_isolation(domain, definition)
    observed = guest_shape(domain)
    if json.loads(json.dumps(observed)) != memory.get("guest_abi"):
        raise ReleaseError("the recovery VM has a different CPU, memory, firmware or disk ABI")

    # Match the destination writers and require separate copies of each artifact.
    entries = domain.qmp("query-block")
    devices = []
    artifact_paths = []
    for disk in definition.findall("devices/disk[@device='disk']"):
        target = disk.find("target").get("dev")
        alias = disk.find("alias").get("name")
        entry = next((item["inserted"] for item in entries if item.get("qdev") == alias), None)
        artifact = directory / f"{target}.qcow2"
        expected = manifest.get("images", {}).get(target)
        if not entry or not expected or expected.get("path") != str(artifact):
            raise ReleaseError("the recovery disk inventory differs from the snapshot")
        artifact_paths.append((artifact, entry))
    if memory.get("nvram"):
        entry = next((item["inserted"] for item in entries if item.get("qdev") == "/machine/system.flash1"), None)
        if not entry:
            raise ReleaseError("the recovery VM is missing the captured EFI NVRAM")
        artifact_paths.append((directory / "_nvram.qcow2", entry))
    destination_directory = Path(request["destination_directory"]).resolve(strict=True)
    if destination_directory == directory.resolve() or destination_directory.name != "ft-memory-restore-" + vm_id:
        raise ReleaseError("the memory recovery destination is not a separate approved workspace")
    for artifact, entry in artifact_paths:
        clone = Path(entry["image"]["filename"])
        if (clone.is_symlink() or clone.parent.resolve() != destination_directory
                or not clone.is_file() or clone.samefile(artifact)):
            raise ReleaseError("memory recovery would write to an unapproved disk")
        devices.append(entry["node-name"])
    source = directory / "memory.qcow2"
    target = destination_directory / "memory.qcow2"
    if memory.get("path") != str(source) or source.is_symlink() or target.exists() or target.is_symlink():
        raise ReleaseError("the recovery memory file is not an unused independent copy")
    command("cp", "--reflink=auto", "--sparse=always", "--", str(source), str(target), timeout=120)
    owner = Path(f"/proc/{identity['pid']}").stat()
    os.chown(target, owner.st_uid, owner.st_gid)
    domain.qmp("blockdev-add", driver="qcow2", file={"driver":"file","filename":str(target)},
               **{"node-name":MEMORY_NODE})
    job_id = "fts-mem-restore"
    domain.qmp("snapshot-load", tag=memory["tag"], vmstate=MEMORY_NODE, devices=[MEMORY_NODE,*devices], **{"job-id":job_id})

    def complete():
        job = next((item for item in domain.qmp("query-jobs") if item.get("id") == job_id), None)
        if not job or job.get("error"):
            raise ReleaseError("QEMU could not load the recovery memory and disk snapshot")
        return job["status"] == "concluded"

    wait_for(complete, "QEMU memory recovery timed out", 90, interval=0.25)
    domain.qmp("job-dismiss", id=job_id)
    if domain.qmp("query-status").get("status") not in {"paused", "prelaunch"} or process_identity(domain) != identity:
        raise ReleaseError("the recovered VM did not remain in the approved isolated state")
    domain.qmp("blockdev-del", **{"node-name":MEMORY_NODE})
    domain.qmp("cont")
    return {"result":"ok","snapshot_id":op_id,"destination_vm_uuid":vm_id,"restored_memory":True}


if __name__ == "__main__":
    parser=argparse.ArgumentParser()
    parser.add_argument("vm")
    parser.add_argument("snapshot_directory", type=Path)
    parser.add_argument("request", type=Path)
    args=parser.parse_args()
    try:
        result=restore_checkpoint(args.snapshot_directory,LiveDomain("qemu:///system",args.vm),trusted_request(args.request))
        print(json.dumps(result))
    except (ReleaseError,OSError,ValueError,KeyError,TypeError,ET.ParseError,subprocess.TimeoutExpired) as error:
        print(json.dumps({"result":"fail","reason":str(error)}))
        sys.exit(1)
