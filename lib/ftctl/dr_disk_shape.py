#!/usr/bin/env python3
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements. See the NOTICE file
# distributed with this work for additional information.
"""Verify ABLESTACK disk mappings at transfer and checkpoint publication."""
import json
import os
from pathlib import Path
import subprocess
import sys

from dr_checkpoint import atomic_json, digest
from dr_export_ownership import BackingChanged, backing_identity, running
from dr_source_migration import filename, matches_rbd, rbd_spec
from qcow2_bitmap_backup import BackupError, QmpClient


class ShapeError(ValueError):
    def __init__(self, message, code=124):
        super().__init__(message)
        self.code = code


def require(condition, message, code=124):
    if not condition:
        raise ShapeError(message, code)


def run(*args):
    return subprocess.check_output(args, text=True, timeout=15, stderr=subprocess.PIPE).strip()


def load(path):
    return json.loads(Path(path).read_text())


def locator(kind, path):
    if kind == "rbd":
        normalized = rbd_spec(path)
        require(normalized, "Invalid RBD disk locator")
        return "rbd:" + normalized
    require(kind == "file" and os.path.isabs(path), "Unsupported or non-absolute disk locator")
    return "file:" + os.path.realpath(path)


def read_disk(location):
    if location.startswith("rbd:"):
        info = json.loads(run("rbd", "info", "--format", "json", location[4:]))
        require(info.get("id") and info.get("block_name_prefix"), "RBD image identity is unavailable")
        cluster = run("ceph", "fsid")
        require(cluster, "Ceph cluster identity is unavailable")
        identity = ["rbd", cluster, info["id"], info["block_name_prefix"]]
        return info["size"], identity
    path = location[5:]
    identity = backing_identity(path)
    # statfs can report the same anonymous filesystem ID on separate GFS2
    # mounts. A shared volume's filesystem UUID is stable across workers.
    fs_uuid = run("findmnt", "-n", "-T", path, "-o", "UUID")
    if fs_uuid:
        identity = [*identity, fs_uuid]
    info = json.loads(run("qemu-img", "info", "--force-share", "--output=json", path))
    return info["virtual-size"], identity


def active_disks(source):
    vm = source.get("externalRef", "")
    name = source.get("instanceName", "")
    if not vm or not name:
        return None
    uri = os.environ.get("FTCTL_PROFILE_PRIMARY_URI", "qemu:///system")
    try:
        active = run("virsh", "-c", uri, "list", "--uuid").splitlines()
    except subprocess.CalledProcessError:
        # A storage worker can have no local libvirt connection.
        return None
    if vm.lower() not in {item.lower() for item in active}:
        return None
    require(run("virsh", "-c", uri, "domuuid", name).lower() == vm.lower(),
            "The running source domain belongs to a different VM")
    client = QmpClient(name, uri=uri, timeout=12)
    blocks = [entry["inserted"] for entry in client.execute("query-block")
              if entry.get("inserted") and not entry["inserted"].get("ro")]
    nodes = {node.get("node-name"): node for node in client.execute("query-named-block-nodes")
             if node.get("active") is True and not node.get("ro")}
    require(all(block.get("node-name") in nodes for block in blocks),
            "A writable source disk could not be identified")
    return [nodes[block["node-name"]] for block in blocks]


def capture(mapping, *, inspect=read_disk, active=active_disks, check_size=False):
    source = mapping["source"]
    disks = mapping["disks"]
    devices = {disk["device"] for disk in disks}
    require(devices and len(devices) == len(disks) == mapping["count"], "Disk count or keys are invalid")
    transports = mapping["transport"]["exports"]
    exports = {item["device"]: item for item in transports}
    require(set(exports) == devices and len(transports) == len(disks),
            "A complete and unique target export set is required", 100)
    endpoints = {item["uri"] for item in transports}
    generations = {item["exportGeneration"] for item in transports}
    hosts = {item["host"] for item in transports}
    require(len(endpoints) == len(disks) and len(generations) == len(hosts) == 1,
            "The target exports belong to different sets", 100)
    nodes = active(source)
    if nodes is not None:
        require(len(nodes) == len(disks), "The writable source disk count has changed")
    records = []
    source_locations, target_locations, source_identities = set(), set(), set()
    for disk in sorted(disks, key=lambda item: item["device"]):
        key = disk["device"]
        size = disk["sizeBytes"]
        src = locator(disk["sourceType"], disk["sourcePath"])
        dst = locator(disk["targetType"], disk["targetPath"])
        require(src not in source_locations and dst not in target_locations, "A disk backing is mapped twice")
        source_locations.add(src)
        target_locations.add(dst)
        target = exports[key]
        require(target.get("targetPath") and locator(disk["targetType"], target["targetPath"]) == dst,
                "The target export maps to a different disk")
        require(type(size) is int and size > 0, f"Missing virtual capacity for {key}")
        if nodes is not None:
            matched = [node for node in nodes if (matches_rbd(filename(node), src) if src.startswith("rbd:")
                       else os.path.realpath(filename(node)) == src[5:])]
            require(len(matched) == 1 and matched[0].get("image", {}).get("virtual-size") == size,
                    f"Live disk mapping or capacity changed for {key}")
        actual_size, identity = inspect(src)
        require(actual_size == size, f"Source virtual capacity changed for {key}")
        backing = tuple(identity)
        require(backing not in source_identities, "A physical source backing is mapped twice")
        source_identities.add(backing)
        if check_size:
            try:
                info = json.loads(run("qemu-img", "info", "--output=json", "-f", "raw", target["uri"]))
            except (subprocess.SubprocessError, OSError) as exc:
                raise ShapeError(f"Target export is unavailable for {key}", 100) from exc
            require(info.get("virtual-size") == size, f"Target export capacity changed for {key}")
        records.append({"device": key, "source": src, "sourceIdentity": identity, "target": dst, "sizeBytes": size})
    body = {"planUuid": mapping["planUuid"], "sourceVmUuid": source.get("externalRef"), "disks": records}
    body["generation"] = digest(body)
    return body, transports


def allow_shape(previous, shape, explicit):
    if not previous or previous == shape:
        return
    require(explicit, "Disk shape changed and requires a new mapping and explicit full reseed", 125)
    require(previous["planUuid"] == shape["planUuid"] and previous["sourceVmUuid"] == shape["sourceVmUuid"],
            "The plan or source VM changed")
    current = {disk["device"]: disk for disk in shape["disks"]}
    for old in previous["disks"]:
        updated = current.get(old["device"])
        require(updated and updated["sizeBytes"] >= old["sizeBytes"], "Disk removal or shrinking is unsupported")
        require(all(updated[k] == old[k] for k in ("source", "sourceIdentity", "target")),
                "Replacing a mapped source or target disk is unsupported")


def target_validate(shape, contract, *, inspect=read_disk):
    proof = dict(shape)
    generation = proof.pop("generation")
    require(generation == digest(proof) and shape["planUuid"] == contract["planUuid"],
            "Disk mapping receipt does not match this checkpoint")
    expected = {d["device"]: d["canonicalLocator"] for d in contract["disks"]}
    observed = {d["device"]: d["target"] for d in shape["disks"]}
    require(len(shape["disks"]) == len(contract["disks"]) == len(expected) and observed == expected,
            "The checkpoint contract is missing a disk or maps a different backing")
    # Check all target disks before creating any new snapshot or sealing any file.
    for disk in shape["disks"]:
        size, _ = inspect(disk["target"])
        require(size == disk["sizeBytes"], f"Target virtual capacity changed for {disk['device']}")


def verify_target_exports(envelope, root, manifest):
    exports = load(manifest)["exports"]
    mapped = {item["device"]: item["target"] for item in envelope["diskShape"]["disks"]}
    observed = {}
    for item in exports:
        kind = item["targetType"]
        observed[item["device"]] = locator(kind, item["targetPath"])
    fingerprints = {item.get("backingFingerprint") for item in exports}
    require(len(exports) == len(mapped) == len(fingerprints) and None not in fingerprints
            and observed == mapped, "Current exports do not match the complete, unique sealed mapping")
    running(root, manifest)


def check_previous(journal, shape, epoch, explicit):
    committed = journal.with_name("disk-shape-committed.json")
    if committed.is_file():
        old = load(committed)
        prior = old["shape"]
        if shape["sourceVmUuid"] != prior["sourceVmUuid"] and epoch > old["authorityEpoch"]:
            return True
        allow_shape(prior, shape, explicit)
        return prior != shape
    old_checkpoint = journal.with_name("checkpoint-committed.json")
    if old_checkpoint.is_file():
        contract = load(old_checkpoint)["contract"]
        candidate = journal.parent / "candidates" / digest(contract["checkpointRef"]) / "manifest.json"
        old_sizes = {disk["device"]: disk["sizeBytes"] for disk in load(candidate)["disks"]} if candidate.is_file() else {}
        current = {disk["device"]: disk for disk in shape["disks"]}
        require(contract["planUuid"] == shape["planUuid"], "Previous checkpoint belongs to another plan")
        changed = len(contract["disks"]) != len(current)
        for old in contract["disks"]:
            size = old_sizes.get(old["device"], 0)
            disk = current.get(old["device"])
            require(disk and disk["target"] == old["canonicalLocator"] and disk["sizeBytes"] >= size,
                    "Replacing, removing or shrinking a disk owned by a previous checkpoint is unsupported")
            changed = changed or size > 0 and disk["sizeBytes"] != size
        require(not changed or explicit, "Legacy checkpoint needs an explicit full reseed for the new shape", 125)
        return changed
    return False


def stage(operation, map_path, journal_path, plan, run_id, sequence, explicit=False, epoch=0):
    journal = Path(journal_path)
    shape, exports = capture(load(map_path), check_size=operation == "begin")
    require(shape["planUuid"] == plan, "The disk mapping belongs to a different plan")
    attempt = {"runUuid": run_id, "sequence": int(sequence), "authorityEpoch": epoch,
               "shape": shape, "exports": exports}
    if operation == "verify":
        require(load(journal) == attempt, "The disk mapping changed during this transfer")
    else:
        changed = check_previous(journal, shape, epoch, explicit)
        interrupted = journal.is_file()
        atomic_json(journal, attempt)
        print("reseed" if changed or interrupted else "ready")


def main():
    try:
        if sys.argv[1] == "target-exports":
            artifact, root, manifest = sys.argv[2:]
            verify_target_exports(load(artifact), root, manifest)
        else:
            operation, disk_map, journal, plan, run_id, sequence, explicit, epoch = sys.argv[1:]
            stage(operation, disk_map, journal, plan, run_id, sequence, explicit == "true", int(epoch))
    except ShapeError as exc:
        print(str(exc), file=sys.stderr)
        return exc.code
    except (OSError, ValueError, KeyError, subprocess.SubprocessError, BackupError, BackingChanged) as exc:
        print(f"Disk shape evidence unavailable: {exc}", file=sys.stderr)
        return 124
    return 0


if __name__ == "__main__":
    sys.exit(main())
