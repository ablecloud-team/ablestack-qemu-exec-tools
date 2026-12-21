# SPDX-License-Identifier: Apache-2.0
"""Retain verified cold failback disks independently of the active VM."""

import argparse
from contextlib import contextmanager
import fcntl
from hashlib import sha256
import ipaddress
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import stat
import struct
import subprocess
import sys
import time
import uuid
from xml.etree import ElementTree as ET

from xcolo_incident import trusted_request, write_record
from xcolo_release import Domain, ReleaseError, command
from xcolo_snapshot import restore as restore_disk

TARGET = re.compile(r"[A-Za-z0-9_-]{1,10}")
SUFFIX = re.compile(r"ftctl-before-failback-[A-Za-z0-9]{8}")
VM = re.compile(r"[A-Za-z0-9_.-]{1,120}")
LOCAL = "qemu:///system"
DAY = 86400


def uuid_of(value):
    return str(uuid.UUID(value))


def sync_path(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def identity(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or path.resolve(strict=True) != path:
        raise ReleaseError("retention member is not a canonical regular file")
    return [info.st_dev, info.st_ino]


def identity_matches(path, expected):
    return identity(path) == expected and path.stat().st_nlink == 1


def fingerprint(path):
    s = path.stat()
    return [*identity(path), s.st_size, s.st_mtime_ns, s.st_ctime_ns]


def digest(path):
    result = sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(8 * 1024 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def validate_ledger(root):
    if root.resolve(strict=True) != root or not root.is_dir() or root.stat().st_uid or root.stat().st_mode & 0o022:
        raise ReleaseError("untrusted failback retention ledger")


@contextmanager
def ledger_lock(root):
    root.mkdir(parents=True, mode=0o700, exist_ok=True)
    validate_ledger(root)
    fd = os.open(root / ".lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def records(root, vm_id):
    return [row for path in root.glob("*.json") if (row := trusted_request(path))["source_vm_uuid"] == vm_id]


def check_capacity(workdir, plan, remote_free):
    allocations = []
    required = {}
    for line in plan.splitlines():
        _, source, fmt, _, _, size = line.split("|")
        image = json.loads(command("qemu-img", "measure", "--output=json", "-O", "qcow2", "--size", size))
        demand = image["fully-allocated"]
        if type(demand) is not int or demand <= 0:
            raise ReleaseError("cannot establish cold failback scratch requirements")
        allocations.append((Path(source), fmt, demand))
    if not allocations:
        raise ReleaseError("empty cold failback storage plan")
    if max(demand for _, _, demand in allocations) > int(remote_free):
        raise ReleaseError("insufficient standby scratch space for cold failback")
    volumes = [(Path(workdir), sum(demand for _, _, demand in allocations))]
    volumes.extend((path.parent, demand) for path, fmt, demand in allocations
                   if fmt == "qcow2" and not str(path).startswith("/dev/"))
    for path, demand in volumes:
        device = path.stat().st_dev
        total, _ = required.get(device, (0, path))
        required[device] = (total + demand, path)
    for total, path in required.values():
        if shutil.disk_usage(path).free < total:
            raise ReleaseError(f"insufficient local scratch or replacement space for cold failback at {path}")


def recovery_record(vm, suffix, generation, definition, plan):
    if not SUFFIX.fullmatch(suffix) or not generation.startswith("protect-" + vm + "-"):
        raise ReleaseError("invalid cold failback recovery generation")
    vm_id = uuid_of(ET.parse(definition).getroot().findtext("uuid"))
    disks = {}
    for line in plan.splitlines():
        target, source, fmt, _, _, size = line.split("|")
        if not TARGET.fullmatch(target) or target in disks or int(size) <= 0:
            raise ReleaseError("invalid cold failback recovery disk")
        if fmt != "qcow2" or source.startswith("/dev/"):
            # Other formats have independent retention. A mixed set remains pinned.
            disks[target] = {"format": fmt, "size": int(size)}
            continue
        path = Path(source)
        disks[target] = {"format": "qcow2", "size": int(size), "path": source + "." + suffix,
                         "identity": identity(path)}
    if not disks:
        raise ReleaseError("empty failback recovery set")
    return {"operation_id": str(uuid.uuid4()), "vm": vm, "source_vm_uuid": vm_id,
            "generation": generation, "definition": Path(definition).read_text(),
            "disks": disks, "completed_at": None, "state": "pending", "pinned": False}


def prepare(root, vm, suffix, generation, definition, plan):
    record = recovery_record(vm, suffix, generation, definition, plan)
    operation = record["operation_id"]
    with ledger_lock(root):
        write_record(root / (operation + ".json"), record)
    return operation


def capture_live(root, vm, suffix, generation, definition, plan):
    """Save the stopped original before the live migration exports its disks for writes."""
    if any(fmt != "qcow2" or source.startswith("/dev/")
           for _, source, fmt, *_ in (line.split("|") for line in plan.splitlines())):
        return ""  # Raw and mixed sets require a separate storage-native recovery contract.
    proposed = recovery_record(vm, suffix, generation, definition, plan)
    sources = {line.split("|")[0]: Path(line.split("|")[1]) for line in plan.splitlines()}
    with ledger_lock(root):
        matching = [r for r in records(root, proposed["source_vm_uuid"]) if
                    r["generation"] == generation and r.get("origin") == "live"]
        if len(matching) > 1:
            raise ReleaseError("more than one live failback recovery set for this generation")
        if matching:
            record = matching[0]
            if record["state"] != "pending" or record["disks"].keys() != sources.keys() or any(
                    (str(sources[target]), proposed["disks"][target]["size"]) != (disk["source"], disk["size"])
                    for target, disk in record["disks"].items()):
                raise ReleaseError("live failback retry plan differs from the retained recovery set")
        else:
            record = proposed
            record["origin"] = "live"
            for target, disk in record["disks"].items():
                disk.update(source=str(sources[target]), source_fingerprint=fingerprint(sources[target]), identity=None)
        operation = record["operation_id"]
        entry = root / (operation + ".json")
        write_record(entry, record)
        requested = {}
        for disk in record["disks"].values():
            source, backup = Path(disk["source"]), Path(disk["path"])
            if disk["identity"] is not None:
                if not identity_matches(backup, disk["identity"]):
                    raise ReleaseError("live failback retry recovery member changed")
                continue
            if fingerprint(source) != disk["source_fingerprint"]:
                raise ReleaseError("original disk changed before the live failback recovery copy was recorded")
            device = source.stat()
            total, _ = requested.get(device.st_dev, (0, source.parent))
            requested[device.st_dev] = (total + device.st_blocks * 512, source.parent)
        for demand, directory in requested.values():
            if shutil.disk_usage(directory).free <= demand:
                raise ReleaseError(f"insufficient space to retain original live failback disks at {directory}")
        for disk in record["disks"].values():
            if disk["identity"] is None:
                save_live_member(disk)
                write_record(entry, record)
        return operation


def save_live_member(disk):
    source, backup = Path(disk["source"]), Path(disk["path"])
    stage = backup.with_name(backup.name + ".partial")
    if stage.exists() or stage.is_symlink():
        staged_identity = identity(stage)
        links = stage.stat().st_nlink
        if links != 1 and (links != 2 or not backup.exists() or identity(backup) != staged_identity):
            raise ReleaseError("untrusted intermediate live failback disk")
        stage.unlink()
    if not backup.exists():
        fd = os.open(stage, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        os.close(fd)
        try:
            # A thick file can contain very little guest data. Use QCOW2's
            # allocation map instead of scanning every byte for zero runs.
            image = json.loads(command("qemu-img", "info", "--output=json", str(source), timeout=60))
            if (image.get("format") != "qcow2" or image.get("virtual-size") != disk["size"]
                    or image.get("snapshots") or image.get("encrypted") or image.get("dirty-flag")
                    or any(key in image.get("format-specific", {}).get("data", {})
                           for key in ("bitmaps", "data-file", "encrypt"))):
                raise ReleaseError("unsupported live recovery image metadata")
            command("qemu-img", "convert", "-f", "qcow2", "-O", "qcow2", "-o",
                    "compat=1.1,extended_l2=on", str(source), str(stage), timeout=1200)
            command("qemu-img", "check", "-q", "-f", "qcow2", str(stage), timeout=120)
            sync_path(stage)
            os.link(stage, backup, follow_symlinks=False)
        finally:
            stage.unlink(missing_ok=True)
        sync_path(backup.parent)
    if fingerprint(source) != disk["source_fingerprint"] or not identity_matches(backup, identity(backup)):
        raise ReleaseError("original or retained live failback disk changed during capture")
    command(sys.executable, str(Path(__file__).with_name("xcolo_verify.py")), "--pair", "qcow2", "qcow2", str(source), str(backup), timeout=75)
    disk["identity"] = identity(backup)


def seal(root, operation, generation=None):
    operation = uuid_of(operation)
    with ledger_lock(root):
        path = root / (operation + ".json")
        record = trusted_request(path)
        if generation is not None and record["generation"] != generation:
            raise ReleaseError("failback retention generation differs from the completed operation")
        if record["state"] != "pending":
            return
        record["completed_at"] = int(time.time())
        disk_members = record["disks"].values()
        if all("path" in d and identity_matches(Path(d["path"]), d["identity"]) for d in disk_members):
            record["state"] = "local"
        else:
            record["pinned"] = True
        write_record(path, record)


def eligible_ids(rows, age_days, keep_count, now):
    verified = sorted((r for r in rows if r["state"] == "archived"),
                      key=lambda r: (r["completed_at"], r["operation_id"]), reverse=True)
    return {r["operation_id"] for r in verified[keep_count:]
            if not r["pinned"] and now - r["completed_at"] >= age_days * DAY}


def peer_uri(value):
    prefix = "qemu+ssh://"
    suffix = "/system"
    if not value.startswith(prefix) or not value.endswith(suffix):
        raise ReleaseError("invalid FT peer URI")
    addr = ipaddress.ip_address(value[len(prefix):-len(suffix)])
    if addr.version != 4:
        raise ReleaseError("invalid FT peer address")
    return value


def guard(paths, peers, extra_dirs=()):
    """Fail closed when a domain, QMP, file or backing reference cannot be checked."""
    if not paths:
        return
    names = {str(p) for p in paths} | {p.name for p in paths if ".ftctl-before-failback-" in p.name}
    inodes = {tuple(identity(p)) for p in paths}
    all_dirs = {p.parent for p in paths} | set(extra_dirs)
    for uri in [LOCAL, *map(peer_uri, peers)]:
        ctl = Domain(uri, "")
        active = set(ctl.virsh("list", "--name").splitlines())
        persistent = set(ctl.virsh("list", "--all", "--persistent", "--name").splitlines())
        for vm in ctl.virsh("list", "--all", "--name").splitlines():
            definitions = [ctl.virsh("dumpxml", vm)]
            if vm in active:
                dom = Domain(uri, vm)
                definitions += [json.dumps(dom.qmp("query-block")), json.dumps(dom.qmp("query-named-block-nodes"))]
                if vm in persistent:
                    definitions.append(ctl.virsh("dumpxml", vm, "--inactive"))
            for snap in ctl.virsh("snapshot-list", vm, "--name").splitlines():
                definitions.append(ctl.virsh("snapshot-dumpxml", vm, snap))
            if any(n in text for n in names for text in definitions):
                raise ReleaseError("a VM or snapshot references the retention member")
    for pid in Path("/proc").iterdir():
        if not pid.name.isdecimal():
            continue
        try:
            descriptors = list((pid / "fd").iterdir())
        except FileNotFoundError:
            continue
        for fd in descriptors:
            try:
                s = fd.stat()
            except FileNotFoundError:
                continue
            if (s.st_dev, s.st_ino) in inodes:
                raise ReleaseError("a live process has a recovery disk open")
    # Managed local and mounted file pools can also contain unattached backing dependents.
    ctl = Domain(LOCAL, "")
    for pool in ctl.virsh("pool-list", "--name").splitlines():
        tree = ET.fromstring(ctl.virsh("pool-dumpxml", pool))
        target = tree.findtext("target/path")
        if target and tree.get("type") in {"dir", "fs", "netfs"}:
            all_dirs.add(Path(target))
    def fail(error):
        raise error

    seen = set()
    for root in sorted(all_dirs):
        for folder, _, files in os.walk(root, followlinks=False, onerror=fail):
            for name in files:
                path = Path(folder) / name
                if path in seen:
                    continue
                seen.add(path)
                if path.is_symlink() or not path.is_file():
                    continue
                with path.open("rb") as stream:
                    header = stream.read(20)
                    if len(header) != 20 or header[:4] != b"QFI\xfb":
                        continue
                    offset, length = struct.unpack(">QI", header[8:20])
                    if not length:
                        continue
                    if not 0 < offset < 32 * 1024 * 1024 or length > 65536:
                        raise ReleaseError("could not verify QCOW2 backing metadata")
                    stream.seek(offset)
                    backing = stream.read(length).decode("utf-8", "surrogateescape")
                    if any(n in backing for n in names):
                        raise ReleaseError("a QCOW2 image references the recovery member")
                    if not re.match(r"^[A-Za-z][A-Za-z0-9+.-]*:", backing):
                        try:
                            backing_stat = (path.parent / backing).stat()
                            if (backing_stat.st_dev, backing_stat.st_ino) in inodes:
                                raise ReleaseError("a QCOW2 image references the recovery member")
                        except FileNotFoundError:
                            continue


def archive_root(pool_uuid):
    pool_uuid = uuid_of(pool_uuid)
    ctl = Domain(LOCAL, "")
    if pool_uuid not in ctl.virsh("pool-list", "--uuid").splitlines():
        raise ReleaseError("retention pool is inactive")
    xml = ET.fromstring(ctl.virsh("pool-dumpxml", pool_uuid))
    target = Path(xml.findtext("target/path") or "")
    if xml.findtext("uuid") != pool_uuid or not target.is_absolute() or target.resolve(strict=True) != target:
        raise ReleaseError("untrusted retention pool")
    if command("findmnt", "-n", "-T", str(target), "-o", "FSTYPE") != "gfs2":
        raise ReleaseError("retention pool is not mounted as GFS2")
    result = target / ".ft-failback-retention"
    result.mkdir(exist_ok=True, mode=0o700)
    if result.resolve(strict=True) != result or result.stat().st_uid or result.stat().st_mode & 0o077:
        raise ReleaseError("retention archive is not private")
    return result


def validate_manifest(path, record, check_contents=False):
    if path.is_symlink() or path.resolve(strict=True) != path:
        raise ReleaseError("untrusted archived recovery directory")
    catalog = trusted_request(path / "manifest.json")
    if (catalog["operation_id"] != record["operation_id"] or catalog["source_vm_uuid"] != record["source_vm_uuid"]
            or catalog["generation"] != record["generation"] or catalog["images"].keys() != record["disks"].keys()):
        raise ReleaseError("archive manifest has a different recovery identity")
    for target, image in catalog["images"].items():
        member = path / (target + ".qcow2")
        if (str(member) != image["path"] or list(fingerprint(member)) != image["fingerprint"]
                or check_contents and digest(member) != image["sha256"]):
            raise ReleaseError("archived recovery member does not match its verified receipt")
    return catalog


def shared_receipt(path, peers):
    seal = digest(path / "manifest.json")
    for uri in peers:
        host = peer_uri(uri).removeprefix("qemu+ssh://").removesuffix("/system")
        bind = " && ".join([shlex.join(["findmnt", "-n", "-T", str(path), "-o", "FSTYPE"]),
                            shlex.join(["sha256sum", "--", str(path / "manifest.json")])])
        report = command("ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "root@" + host,
                         bind, timeout=20).splitlines()
        if len(report) != 2 or report[0] != "gfs2" or report[1].split()[0] != seal:
            raise ReleaseError("another FT host did not verify the shared archive receipt")


def move(record, root, pool, peers):
    archive = archive_root(pool)
    final = archive / record["operation_id"]
    if record["state"] == "archived" and record.get("local_removed"):
        validate_manifest(final, record)
        return
    sources = {target: Path(disk["path"]) for target, disk in record["disks"].items()}
    present = [p for p in sources.values() if p.exists()]
    for target, p in sources.items():
        if p in present and not identity_matches(p, record["disks"][target]["identity"]):
            raise ReleaseError("local recovery disk identity changed")
    if record["state"] == "local" and not final.exists():
        if len(present) != len(sources):
            raise ReleaseError("local recovery set is incomplete")
        guard(present, peers)
        if shutil.disk_usage(archive).free < sum(d["size"] for d in record["disks"].values()):
            raise ReleaseError("insufficient GFS2 space for the verified recovery set")
        staging = archive / (record["operation_id"] + ".partial")
        if staging.is_symlink():
            raise ReleaseError("untrusted temporary archive")
        staging.mkdir(mode=0o700, exist_ok=True)
        if staging.resolve(strict=True) != staging or staging.stat().st_uid or staging.stat().st_mode & 0o077:
            raise ReleaseError("untrusted temporary archive")
        manifest = {"operation_id": record["operation_id"], "source_vm_uuid": record["source_vm_uuid"],
                    "generation": record["generation"], "images": {}, "definition": record["definition"]}
        for target, source in sources.items():
            before = fingerprint(source)
            chain = json.loads(command("qemu-img", "info", "--output=json", "--backing-chain", str(source)))
            if any(image.get("snapshots") or image.get("encrypted") or any(
                    key in image.get("format-specific", {}).get("data", {}) for key in ("bitmaps", "data-file", "encrypt"))
                   for image in chain):
                raise ReleaseError("recovery image metadata requires explicit preservation")
            dependencies = {Path(image["filename"]): fingerprint(Path(image["filename"])) for image in chain}
            destination = staging / (target + ".qcow2")
            if destination.exists() or destination.is_symlink():
                identity(destination)
                destination.unlink()
            command("qemu-img", "convert", "-f", "qcow2", "-O", "qcow2", str(source), str(destination), timeout=3600)
            command(sys.executable, str(Path(__file__).with_name("xcolo_verify.py")), "--pair", "qcow2", "qcow2", str(source), str(destination), timeout=75)
            command("qemu-img", "check", "-q", str(destination), timeout=120)
            copied = json.loads(command("qemu-img", "info", "--output=json", str(destination)))
            if copied.get("backing-filename") or copied.get("virtual-size") != record["disks"][target]["size"]:
                raise ReleaseError("archived disk is not the expected standalone recovery image")
            if fingerprint(source) != before or any(fingerprint(path) != facts for path, facts in dependencies.items()):
                raise ReleaseError("source or backing changed while archiving recovery disk")
            sync_path(destination)
            manifest["images"][target] = {
                "path": str(final / destination.name), "format": "qcow2", "virtual_size": record["disks"][target]["size"],
                "sha256": digest(destination), "fingerprint": fingerprint(destination)}
        write_record(staging / "manifest.json", manifest)
        staging.rename(final)
        sync_path(archive)
    validate_manifest(final, record, check_contents=True)
    shared_receipt(final, peers)
    record.update(state="archived", archive_pool=pool, archive_directory=str(final))
    write_record(root / (record["operation_id"] + ".json"), record)
    # Retrying after a crash removes only members with the recorded identity.
    if present:
        guard(present, peers)
    for target, source in sources.items():
        if source.exists():
            if not identity_matches(source, record["disks"][target]["identity"]):
                raise ReleaseError("local recovery disk identity changed")
            source.unlink()
            sync_path(source.parent)
    record["local_removed"] = True
    write_record(root / (record["operation_id"] + ".json"), record)


def expire(record, root, peers):
    if not record.get("local_removed"):
        raise ReleaseError("local archive removal has not completed")
    final = archive_root(record["archive_pool"]) / record["operation_id"]
    retiring = final.with_suffix(".retiring")
    if record["state"] != "expiring":
        manifest = validate_manifest(final, record)
        paths = [Path(d["path"]) for d in manifest["images"].values()]
        expected = {"manifest.json", *[p.name for p in paths]}
        expected.update(p.name for p in final.glob("restore-*.json")
                        if re.fullmatch(r"restore-[0-9a-f-]{36}\.json", p.name)
                        and trusted_request(p).get("state") == "completed")
        if {p.name for p in final.iterdir()} != expected:
            raise ReleaseError("archive contains an unresolved recovery request or an unexpected file")
        record.update(state="expiring", expiry_members={name: fingerprint(final / name) for name in expected})
        write_record(root / (record["operation_id"] + ".json"), record)
    if final.exists():
        guard([final / f"{target}.qcow2" for target in record["disks"]], peers)
        if retiring.exists() or final.resolve(strict=True) != final:
            raise ReleaseError("untrusted archive expiry directory")
        final.rename(retiring)
        sync_path(final.parent)
    if retiring.exists():
        if retiring.resolve(strict=True) != retiring:
            raise ReleaseError("untrusted archive expiry directory")
        paths = list(retiring.iterdir())
        if any(p.name not in record["expiry_members"] or fingerprint(p) != record["expiry_members"][p.name] for p in paths):
            raise ReleaseError("unexpected archive expiry contents")
        guard([p for p in paths if p.suffix == ".qcow2"], peers)
        for path in paths:
            path.unlink()
        retiring.rmdir()
        sync_path(final.parent)
    record["state"] = "expired"
    write_record(root / (record["operation_id"] + ".json"), record)


def list_copies(root, vm, vm_id, age, count):
    # Journals are published with atomic renames. Reads can report pending
    # or expiring without waiting for long QEMU and shared-filesystem operations.
    if root.exists() or root.is_symlink():
        validate_ledger(root)
    rows = records(root, vm_id)
    if any(r["vm"] != vm for r in rows):
        raise ReleaseError("failback retention VM identity does not match")
    expired = eligible_ids(rows, age, count, int(time.time()))
    views = [{"id": r["operation_id"], "state": r["state"], "generation": r["generation"],
              "completed_at": r["completed_at"], "pinned": r["pinned"],
              "archive_pool": r.get("archive_pool"),
              "cleanup_pending": r["state"] == "archived" and not r.get("local_removed"),
              "eligible": r["operation_id"] in expired and bool(r.get("local_removed")),
              "references": [d["path"] for d in r["disks"].values() if "path" in d],
              "archive_directory": r.get("archive_directory"),
              "disks": [{"target": key, "size": value["size"]} for key, value in r["disks"].items()
                        if value.get("format") == "qcow2" and key != "nvram"]} for r in rows if r["state"] != "expired"]
    disk = shutil.disk_usage(root if root.exists() else root.parent)
    return {"result": "ok", "copies": views, "local_used_percent": disk.used * 100 // disk.total}


def run(root, vm, request):
    vm_id = uuid_of(request["source_vm_uuid"])
    action = request["action"]
    age = request.get("days", 30)
    count = request.get("copies", 3)
    if type(age) is not int or not 1 <= age <= 3650 or type(count) is not int or not 1 <= count <= 100:
        raise ReleaseError("invalid failback retention policy")
    peers = request.get("peers", [])
    if not isinstance(peers, list) or len(peers) > 100:
        raise ReleaseError("invalid FT peer observations")
    peers = sorted({peer_uri(p) for p in peers})
    if action == "list":
        return list_copies(root, vm, vm_id, age, count)
    if action == "probe":
        archive = archive_root(request["archive_pool"])
        disk = shutil.disk_usage(archive)
        return {"result": "ok", "free_bytes": disk.free, "used_percent": disk.used * 100 // disk.total}
    if action in {"archive", "expire"} and not peers:
        raise ReleaseError("another registered FT host must confirm the shared storage")
    with ledger_lock(root):
        rows = records(root, vm_id)
        if any(r["vm"] != vm for r in rows):
            raise ReleaseError("failback retention VM identity does not match")
        expired = eligible_ids(rows, age, count, int(time.time()))
        operation = uuid_of(request["id"])
        row = next((r for r in rows if r["operation_id"] == operation), None)
        if row is None:
            raise ReleaseError("no verified failback retention record for this VM")
        if action in {"pin", "unpin"} and row["state"] in {"local", "archived"}:
            row["pinned"] = action == "pin"
            write_record(root / (operation + ".json"), row)
        elif action == "archive" and row["state"] in {"local", "archived"} and row["completed_at"]:
            pool = uuid_of(request["archive_pool"])
            if row.get("archive_pool", pool) != pool:
                raise ReleaseError("archive pool changed")
            move(row, root, pool, peers)
        elif action == "expire" and (operation in expired or row["state"] == "expiring"):
            expire(row, root, peers)
        elif action == "expire" and row["state"] == "expired":
            pass
        elif action == "restore" and row["state"] == "archived":
            if request.get("disk_target") == "nvram":
                raise ReleaseError("NVRAM is retained as metadata for the complete recovery set")
            archive = archive_root(row["archive_pool"])
            validate_manifest(archive / operation, row, check_contents=True)
            request.update(snapshot_id=operation)
            return restore_disk(archive, request)
        else:
            raise ReleaseError("retention operation is blocked by state, protection or policy")
        return {"result": "ok", "id": operation, "state": row["state"]}


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("root", type=Path)
    parser.add_argument("vm")
    parser.add_argument("action", choices=["check-capacity", "prepare", "capture-live", "seal", "request"])
    parser.add_argument("values", nargs="+")
    args = parser.parse_args()
    try:
        if not VM.fullmatch(args.vm) or args.vm in {".", ".."}:
            raise ReleaseError("invalid FT guest name")
        if args.action == "check-capacity":
            check_capacity(*args.values)
        elif args.action == "prepare":
            print(prepare(args.root, args.vm, *args.values))
        elif args.action == "capture-live":
            print(capture_live(args.root, args.vm, *args.values))
        elif args.action == "seal":
            seal(args.root, *args.values)
        else:
            print(json.dumps(run(args.root, args.vm, trusted_request(Path(args.values[0])))))
    except (ReleaseError, ValueError, TypeError, KeyError, OSError, ET.ParseError, subprocess.TimeoutExpired) as error:
        print(json.dumps({"result": "fail", "reason": str(error)}))
        sys.exit(1)
