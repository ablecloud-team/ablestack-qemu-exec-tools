# SPDX-License-Identifier: Apache-2.0
"""Explicit, generation-scoped review of already restarted RAW primaries.

The operator must recover and reconcile divergent writes separately first.
This module never merges, moves or deletes an image.
"""
import json
import os
from pathlib import Path
import re
import sys

from xcolo_incident import trusted_request, write_record
from xcolo_overlay_gc import Store, directory, file_info, generation_of, identity, require
from xcolo_release import Domain, ReleaseError, command, process_identity

ARCHIVE = Path("/var/lib/ablestack-vm-ftctl-recovery")
STATE = Path("/run/ablestack-vm-ftctl/state")


def facts(path):
    info = file_info(path)
    return identity(info) + [info.st_size, info.st_ctime_ns, info.st_mtime_ns]


def verify_copy(source, saved):
    before = facts(source), facts(saved)
    require(before[0][:2] != before[1][:2] and before[0][2] == before[1][2], "dependent or incomplete archive")
    # Compare only the detached overlay's allocated QCOW2 file extents.
    # Sparse holes in an independently created copy must not hide extra writes.
    with source.open("rb") as a, saved.open("rb") as b:
        import errno
        for fd in (a.fileno(), b.fileno()):
            pos = 0
            while pos < before[0][2]:
                try:
                    pos = os.lseek(fd, pos, os.SEEK_DATA)
                except OSError as e:
                    if e.errno == errno.ENXIO:
                        break
                    raise
                end = os.lseek(fd, pos, os.SEEK_HOLE)
                while pos < end:
                    size = min(end - pos, 1 << 20)
                    data = os.pread(a.fileno(), size, pos)
                    require(len(data) == size and data == os.pread(b.fileno(), size, pos), "archive differs")
                    pos += size
    require(before == (facts(source), facts(saved)), "overlay changed during review")


def inspect(store, gen, archive, review):
    state = store.runtime_state()
    expected = dict(active_side="primary", fencing_state="clear", protection_state="error",
                    transport_state="failed", conversion_stage="handshake_failed",
                    xcolo_primary_safe_fail_recovery="restored_from_backup", xcolo_overlay_generation=gen)
    require(all(state.get(k) == v for k, v in expected.items()), "not a restored failed generation")
    row = store.read(gen)
    require(row["role"] == "primary" and row["exposed"] and not row["retired"]
            and not row["terminal"] and row["standby"] == state["secondary_vm_name"], "invalid ownership")
    vm = Domain("qemu:///system", store.vm)
    proc = process_identity(vm)
    require(proc["uuid"] == row["source_uuid"] and vm.qmp("query-status")["running"]
            and vm.qmp("query-colo-status")["mode"] == "none", "primary changed")
    require(not Domain(row["peer_uri"], row["standby"]).active(), "peer still active")
    for query in ("query-block-jobs", "query-jobs", "query-block-exports"):
        require(not vm.qmp(query), "storage busy")
    blocks = [item["inserted"] for item in vm.qmp("query-block") if not item.get("removable")]
    paths = {item["file"] for item in blocks if not item["ro"] and item["drv"] == "host_device"}
    plan = state["xcolo_disk_plan"].split(";")
    require(len(paths) == len(blocks) == len(plan) == len(row["expected"]) > 0, "incomplete disk set")
    members = {}
    snapshot = "ft-recovery-" + gen
    for entry in plan:
        target, source, fmt, kind, peer = entry.split("|")
        require(re.fullmatch(r"sd[a-z]+", target) and source in paths and fmt == "raw" and kind == "block"
                and re.fullmatch(r"/dev/rbd/[\w.-]+/[\w.-]+", source), "unsupported recovery disk")
        paths.remove(source)
        name = "primary-active-" + target + ".qcow2"
        image = store.root / gen / name
        require(identity(file_info(image)) == row["members"][name], "unexpected overlay")
        peer_file = Path(peer)
        require(peer_file.is_absolute() and peer_file.name not in ("", ".", ".."), "invalid peer image")
        backup = archive / peer_file.name
        size = os.stat(source).st_rdev
        require(size and facts(backup)[:2] != facts(peer_file)[:2], "missing independent peer copy")
        spec = source[len("/dev/rbd/"):] + "@" + snapshot
        snap = json.loads(command("rbd", "info", spec, "--format", "json"))
        require(snap["size"] == int(command("blockdev", "--getsize64", source)), "wrong snapshot size")
        snap_id = next(item["id"] for item in json.loads(command(
            "rbd", "snap", "ls", source[len("/dev/rbd/"):], "--format", "json")) if item["name"] == snapshot)
        if review:
            verify_copy(image, archive / name)
            for copy in (backup, archive / name):
                meta = json.loads(command("qemu-img", "info", "--output=json", str(copy)))
                require(meta["format"] == "qcow2" and meta["virtual-size"] == snap["size"]
                        and not meta.get("backing-filename"), "invalid recovery image")
                command("qemu-img", "check", "-q", str(copy), timeout=120)
        members[name] = [facts(image), facts(archive / name), facts(backup), facts(peer_file),
                         spec, snap_id, snap["id"], snap["size"], size]
    require(set(members) == set(row["expected"]) == set(row["members"]) ==
            {p.name for p in (store.root / gen).glob("primary-active*.qcow2")}, "unexpected member")
    require(process_identity(vm) == proc, "primary restarted")
    return dict(process=proc, generation=gen, members=members, plan=plan,
                evidence=facts(archive / "resolution.json"))


def main(action, vm, gen, root, xml):
    require(action in ("confirm-recovered", "verify"), "unknown action")
    store = Store(root, xml, STATE, vm)
    archive = ARCHIVE / generation_of(vm, gen)
    directory(ARCHIVE)
    directory(archive)
    review = trusted_request(archive / "resolution.json")
    require(review["generation"] == gen and review["vm"] == vm and review["resolved"] is True
            and review["evidence"] and review["recovered_files"], "unresolved writes")
    for name, stamp in review["recovered_files"].items():
        require(Path(name).name == name and facts(archive / name) == stamp, "recovery evidence changed")
    receipt = archive / "reviewed.json"
    proof = inspect(store, gen, archive, action == "confirm-recovered")
    if action == "confirm-recovered" and not receipt.exists():
        write_record(receipt, proof)
    require(trusted_request(receipt) == proof, "stale recovery review")


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (ReleaseError, OSError, KeyError, StopIteration, ValueError, TypeError) as exc:
        sys.exit("settlement blocked: " + str(exc))
