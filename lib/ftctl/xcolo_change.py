# SPDX-License-Identifier: Apache-2.0
"""Verify generation-bound Cloud FT change plans without changing guest data."""

import argparse
from pathlib import Path
import subprocess
import sys
from xml.etree import ElementTree as ET
import json
import uuid

from xcolo_incident import VM_NAME, read_record, request_identity, trusted_request, write_record
from xcolo_live import load_receipt, source_disks, verify_roots
from xcolo_shape import expected_shape, image_path, verify_guest_pair, verify_requested_primary, verify_requested_shape
from xcolo_snapshot import capture
from xcolo_release import Disk, Domain, LiveDomain, ReleaseError, named_nodes, passive_peer, process_identity

TERMINAL = {"completed", "aborted"}


def host_uuid(domain):
    return str(uuid.UUID(ET.fromstring(domain.virsh("capabilities")).findtext("./host/uuid")))


def require_idle(domain):
    if domain.qmp("query-block-jobs") or domain.qmp("query-jobs"):
        raise ReleaseError("a QEMU block or migration job is already active")


def disk_plan(args, vm):
    values = {}
    for entry in args.disk_plan.split(";"):
        if not entry:
            continue
        target, path, fmt, _, _ = entry.split("|", 4)
        if target in values or not path.startswith("/") or fmt not in {"qcow2", "raw"}:
            raise ReleaseError("invalid protected disk plan")
        values[target] = (path, fmt)
    if not values:
        raise ReleaseError("protected disk plan is empty")
    generation = args.current_generation
    if not generation.startswith(f"protect-{vm}-") or args.runtime.name != generation:
        raise ReleaseError("runtime directory does not belong to the current generation")
    return [Disk(args.runtime, f"{target}|{path}|{fmt}", args.nbd_prefix)
            for target, (path, fmt) in values.items()]


def request_plan(request, vm):
    identity = request_identity(request, vm)
    operation = request["operation"]
    if operation not in {"snapshot", "shape", "offering"}:
        raise ReleaseError("invalid FT change operation")
    plan = {
        "vm": vm,
        "vm_uuid": identity["vm_uuid"],
        "source_host_uuid": identity["host_uuid"],
        "target_vm_uuid": str(uuid.UUID(request["target_vm_uuid"])),
        "target_host_uuid": str(uuid.UUID(request["target_host_uuid"])),
        "operation_id": str(uuid.UUID(request["operation_id"])),
        "operation": operation,
        "generation": identity["generation"],
    }
    if operation != "snapshot":
        plan["expected_shape"] = expected_shape(request)
    elif request.get("include_memory"):
        plan["include_memory"] = request["include_memory"]
    return plan


def verify_pair(args, primary, peer, plan, generation):
    if (args.current_generation != generation or args.transport != "mirroring"
            or args.active_side != "primary" or args.fencing != "clear"):
        raise ReleaseError("the requested FT generation is not mirroring on the primary")
    if primary.uuid() != plan["vm_uuid"]:
        raise ReleaseError("primary domain identity is unconfirmed")
    if primary.qmp("query-colo-status").get("mode") != "primary":
        raise ReleaseError("active COLO primary is unconfirmed")
    if primary.qmp("query-status").get("status") not in {"running", "colo"}:
        raise ReleaseError("primary is not executing its COLO generation")
    require_idle(primary)
    disks = disk_plan(args, plan["vm"])
    verify_roots(primary, disks, args.definition.read_text())
    graph = primary.graph()
    if any(disk.colo not in graph.roots or graph.children(disk.colo, "children.1") != {disk.nbd}
           for disk in disks):
        raise ReleaseError("verified primary disks do not have their replica attached")
    if not passive_peer(peer, {plan["vm_uuid"], plan["target_vm_uuid"]}, disks):
        raise ReleaseError("passive peer for the requested generation is absent")
    require_idle(peer)
    return [disk.target for disk in disks]


def standalone_writers(args, primary, peer, plan, *, idle=True):
    if args.transport != "standby_maintenance" or args.fencing not in {"", "clear"}:
        raise ReleaseError("planned standby maintenance is not confirmed")
    if peer.active():
        raise ReleaseError("the previous standby is still active")
    if (primary.uuid() != plan["vm_uuid"] or primary.qmp("query-status").get("status") != "running"
            or primary.qmp("query-colo-status").get("mode") != "none"):
        raise ReleaseError("standalone original execution is unconfirmed")
    if idle:
        require_idle(primary)
    receipt = load_receipt(args, primary)
    if receipt["identity"] != plan["process"]:
        raise ReleaseError("the original process changed before the standby was detached")
    definition = receipt["definition"]
    expected = source_disks(definition, primary.name, plan["vm_uuid"])
    xml = ET.fromstring(definition)
    firmware = {f"/machine/system.flash{index}": xml.findtext(f"os/{name}")
                for index, name in enumerate(("loader", "nvram"))}

    def image_key(driver, filename):
        if driver == "raw" and filename.startswith("json:"):
            driver_options = json.loads(filename[5:]).get("file", {})
            if driver_options.get("driver") == "rbd":
                filename = f"/dev/rbd/{driver_options.get('pool')}/{driver_options.get('image')}"
        if driver == "raw" and filename.startswith("rbd:"):
            filename = "/dev/rbd/" + filename[4:].split(":", 1)[0]
        return driver, filename

    graph = primary.graph()
    nodes = named_nodes(primary)
    if any(node.get("drv") in {"nbd", "quorum", "replication"} for node in nodes.values()):
        raise ReleaseError("a COLO disk or replica is still present")
    actual = {}
    for entry in primary.qmp("query-block"):
        disk = entry.get("inserted")
        if not disk or entry.get("removable"):
            continue
        filename = disk.get("image", {}).get("filename", "")
        if entry.get("qdev") in firmware and filename == firmware[entry["qdev"]]:
            continue
        if disk.get("node-name") not in graph.roots:
            raise ReleaseError("standalone writer is not a guest disk root")
        identity = image_key(disk.get("drv"), filename)
        size = disk.get("image", {}).get("virtual-size")
        if identity in actual or disk.get("ro") or not isinstance(size, int) or size <= 0:
            raise ReleaseError("standalone disk writer is ambiguous")
        actual[identity] = (disk["node-name"], size)
    if set(actual) != {(fmt, path) for path, fmt, _ in expected.values()} or len(actual) != len(expected):
        raise ReleaseError("standalone disks do not match the released definition")
    return {target: actual[(fmt, path)] for target, (path, fmt, _) in sorted(expected.items())}


def verify_standalone(args, primary, peer, plan):
    return list(standalone_writers(args, primary, peer, plan))


def guest_platform(abi):
    return {key: abi[key] for key in ("machine", "arch", "firmware", "cpu_model")}


def requested_guest_proof(args, primary, peer, plan, expected):
    abi = verify_guest_pair(primary, peer, args.definition.read_text())
    platform = guest_platform(abi)
    if platform != plan.get("platform", platform):
        raise ReleaseError("the guest machine, firmware or CPU feature set changed")
    if expected:
        disk_layouts = {}
        for line in args.disk_plan.split(";"):
            if line:
                target, source, _, _, replica = line.split("|", 4)
                disk_layouts[target] = (source, replica)
        verify_requested_shape(abi, plan["expected_shape"], disk_layouts)
        replica_nodes = named_nodes(peer)
        for target, expected_disk in plan["expected_shape"]["disks"].items():
            backing = replica_nodes.get(f"ftctl-parent-{target}", {})
            image = backing.get("image", {})
            if (backing.get("drv") != expected_disk.get("standby_format", expected_disk["guest"]["format"])
                    or image.get("virtual-size") != expected_disk["guest"]["virtual_size"]
                    or image_path(image.get("filename", "")) != expected_disk["standby_path"]):
                raise ReleaseError(f"{target}: actual standby backing disk differs from the approved mapping")
    return platform


def run(args, primary, peer):
    request = trusted_request(args.request)
    plan = request_plan(request, primary.name)
    record = read_record(args.plan)
    same_request = record and all(record.get(key) == value for key, value in plan.items())
    if record and not same_request and (record.get("operation_id") == plan["operation_id"]
                                        or record.get("phase") not in TERMINAL):
        raise ReleaseError("another FT change request already owns this VM")
    if args.action == "status":
        if not same_request:
            raise ReleaseError("FT change request has no runtime record")
        return record
    if same_request and record["phase"] in TERMINAL:
        if (args.action, record["phase"]) in {("complete", "completed"), ("abort", "aborted")}:
            return record
        raise ReleaseError("the FT change request is already terminal")

    hosts = {"primary": host_uuid(primary), "peer": host_uuid(peer)}
    if hosts["primary"] == hosts["peer"] or (same_request and record["hosts"] != hosts):
        raise ReleaseError("the verified FT hosts changed")
    if args.action == "begin":
        targets = verify_pair(args, primary, peer, plan, plan["generation"])
        process = process_identity(primary)
        if same_request:
            if record["phase"] != "prepared" or record["process"] != process:
                raise ReleaseError("the verified FT source changed")
            return record
        record = {"version": 1, "result": "ok", **plan, "hosts": hosts,
                  "process": process, "phase": "prepared", "disks": targets}
        if plan["operation"] != "snapshot":
            record["platform"] = requested_guest_proof(args, primary, peer, plan, plan["operation"] == "offering")
    elif not same_request or record["phase"] not in {"prepared", "standalone", "shape_verified"}:
        raise ReleaseError("FT change request has no verified preparation")
    elif args.action == "standalone":
        if record["phase"] == "shape_verified":
            raise ReleaseError("the approved shape was already applied")
        record.update(phase="standalone", disks=verify_standalone(args, primary, peer, record))
    elif args.action == "shape":
        if (plan["operation"] not in {"shape", "offering"} or record["phase"] not in {"standalone", "shape_verified"}
                or args.transport != "standby_maintenance" or args.active_side != "primary"
                or args.fencing not in {"", "clear"} or args.current_generation not in {"", plan["generation"]}
                or peer.active() or primary.uuid() != plan["vm_uuid"]
                or primary.qmp("query-status").get("status") != "running"
                or primary.qmp("query-colo-status").get("mode") != "none"):
            raise ReleaseError("the original is not authorised for the approved hardware change")
        require_idle(primary)
        released = read_record(args.receipt)
        if not released or released.get("identity") != record.get("process") or not released.get("definition"):
            raise ReleaseError("the standalone source definition no longer matches the approved plan")
        abi = verify_requested_primary(primary, released["definition"], plan["expected_shape"])
        if guest_platform(abi) != record["platform"]:
            raise ReleaseError("the hardware change altered the guest machine, firmware or CPU model")
        record.update(phase="shape_verified", applied_process=process_identity(primary))
    elif args.action == "snapshot":
        definition = load_receipt(args, primary)["definition"] if plan.get("include_memory") else None
        record = capture(primary, record, args.plan, args.plan.parents[2] / "planned-snapshots", request,
                         lambda idle=True: standalone_writers(args, primary, peer, record, idle=idle),
                         recovery_definition=definition)
    elif args.action == "complete":
        if record.get("disk_snapshot", {}).get("state") == "pending":
            raise ReleaseError("snapshot has unconfirmed work; retry the same snapshot request")
        generation = request["replacement_generation"]
        required = "standalone" if plan["operation"] == "snapshot" else "shape_verified"
        if record["phase"] != required or generation == plan["generation"]:
            raise ReleaseError("the request needs a verified standalone and replacement generation")
        targets = verify_pair(args, primary, peer, plan, generation)
        if plan["operation"] != "snapshot":
            requested_guest_proof(args, primary, peer, record, True)
        record.update(phase="completed", replacement_generation=generation, disks=targets)
    else:
        verify_pair(args, primary, peer, plan, plan["generation"])
        if record["phase"] != "prepared" or process_identity(primary) != record["process"]:
            raise ReleaseError("abort cannot relinquish an unconfirmed active source")
        record["phase"] = "aborted"

    write_record(args.plan, record)
    return record


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("begin", "status", "standalone", "shape", "snapshot", "complete", "abort"))
    parser.add_argument("vm")
    parser.add_argument("peer_name")
    parser.add_argument("peer_uri")
    parser.add_argument("request", type=Path)
    parser.add_argument("plan", type=Path)
    parser.add_argument("receipt", type=Path)
    parser.add_argument("definition", type=Path)
    parser.add_argument("runtime", type=Path)
    parser.add_argument("disk_plan")
    parser.add_argument("nbd_prefix")
    parser.add_argument("current_generation")
    parser.add_argument("transport")
    parser.add_argument("active_side")
    parser.add_argument("fencing")
    args = parser.parse_args()
    if (not VM_NAME.fullmatch(args.vm) or not VM_NAME.fullmatch(args.peer_name)
            or args.peer_name == args.vm or ".." in (args.vm, args.peer_name)
            or "." in (args.vm, args.peer_name) or not args.peer_uri.startswith("qemu+ssh://")
            or not args.plan.parent.is_dir() or args.plan.parent.is_symlink() or args.plan.is_symlink()):
        raise ReleaseError("invalid Cloud FT runtime binding")
    record = run(args, LiveDomain("qemu:///system", args.vm), Domain(args.peer_uri, args.peer_name))
    if record.get("disk_snapshot", {}).get("state") == "pending":
        record["disk_snapshot"] = {"state": "pending"}
    print(json.dumps(record))


if __name__ == "__main__":
    try:
        main()
    except (ReleaseError, OSError, ValueError, TypeError, KeyError, ET.ParseError, subprocess.TimeoutExpired) as error:
        print(json.dumps({"version": 1, "result": "fail", "reason": str(error)}))
        sys.exit(1)
