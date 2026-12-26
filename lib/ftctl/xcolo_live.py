"""Reuse a released Mold FT primary process and its registered storage."""

import argparse
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time
from xml.etree import ElementTree as ET

from xcolo_mirror import LiveMirrors
from xcolo_release import Disk, LiveDomain, ReleaseError, command, interrupt_release, named_nodes, process_identity, wait_for


def replace_file(path, content):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    descriptor, location = tempfile.mkstemp(prefix=path.name + ".", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w") as output:
            output.write(content)
        os.replace(location, path)
    finally:
        Path(location).unlink(missing_ok=True)


def source_disks(definition, vm, uuid):
    xml = ET.fromstring(definition)
    if xml.findtext("name") != vm or xml.findtext("uuid") != uuid:
        raise ReleaseError("released VM definition identity is unconfirmed")
    disks = {}
    for node in xml.findall("devices/disk"):
        if node.get("device") != "disk":
            continue
        target_node, driver_node, source = (node.find(element) for element in ("target", "driver", "source"))
        if target_node is None or driver_node is None or source is None:
            raise ReleaseError("released VM disk definition is incomplete")
        target = target_node.get("dev", "")
        driver = driver_node.get("type")
        disk_type = node.get("type")
        if disk_type == "network" and source.get("protocol") == "rbd":
            disk_type = "block"
            path = "/dev/rbd/" + source.get("name", "").lstrip("/")
        else:
            path = source.get("file" if disk_type == "file" else "dev", "")
        if (not re.fullmatch(r"[a-zA-Z0-9_-]{1,10}", target) or target in disks or not path.startswith("/") or re.search(r"[|;\r\n]", path)
                or (disk_type, driver) not in {("file", "qcow2"), ("block", "raw")}):
            raise ReleaseError("released VM contains an unsupported or ambiguous disk")
        disks[target] = (path, driver, disk_type)
    if not disks:
        raise ReleaseError("released VM has no verified root or data disk")
    return disks


def capture(args, primary):
    identity = process_identity(primary)
    definition = args.definition.read_text()
    source_disks(definition, primary.name, identity["uuid"])
    replace_file(args.receipt, json.dumps({"identity": identity, "definition": definition}))


def load_receipt(args, primary):
    receipt = json.loads(args.receipt.read_text())
    if receipt["identity"] != process_identity(primary):
        raise ReleaseError("released VM process has changed")
    return receipt


def recover(args, primary):
    receipt = load_receipt(args, primary)
    disks = source_disks(receipt["definition"], primary.name, receipt["identity"]["uuid"])
    # A clean libvirt restart after an early boot failure has ordinary
    # libvirt disk nodes, not a released COLO graph. Do not attempt a pivot.
    if not any(name.startswith("ftctl-primary-parent-") for name in named_nodes(primary)):
        raise ReleaseError("ordinary primary requires cold initialization")
    args.definition.parent.mkdir(parents=True, exist_ok=True)
    replace_file(args.definition, receipt["definition"])
    for target, (path, driver, disk_type) in disks.items():
        print(f"{target}|{path}|{driver}|{disk_type}")


def overlay_options(disk):
    return {"driver": "qcow2", "node-name": disk.active,
            "file": {"driver": "file", "node-name": f"{disk.active}-file", "filename": str(disk.active_path)}}


def pivot(primary, target, device, job):
    primary.qmp("blockdev-mirror", device=device, target=target, sync="none", **{"job-id": job})

    def ready():
        result = next((item for item in primary.qmp("query-block-jobs") if item["device"] == job), None)
        if result is None or result.get("io-status") != "ok":
            raise ReleaseError(f"{job}: empty block pivot failed")
        return result["ready"]

    try:
        wait_for(ready, f"{job}: empty block pivot is pending", 15, interval=0.05)
        primary.qmp("block-job-complete", device=job)
        wait_for(lambda: target in primary.graph().roots, f"{job}: new disk root is unconfirmed", 15, interval=0.05)
    except (ReleaseError, OSError, subprocess.TimeoutExpired):
        def pending():
            return any(item["device"] == job for item in primary.qmp("query-block-jobs"))

        if pending():
            primary.qmp("block-job-cancel", device=job, force=True)
            wait_for(lambda: not pending(), f"{job}: unable to cancel block pivot", 15)
        raise


def trusted_disks(args, primary):
    receipt = load_receipt(args, primary)
    stored = source_disks(receipt["definition"], primary.name, receipt["identity"]["uuid"])
    if (not args.runtime.is_dir() or args.runtime.resolve() != args.runtime.absolute()
            or not args.runtime.name.startswith(f"protect-{primary.name}-")):
        raise ReleaseError("live FT overlay generation does not belong to this VM")
    plans = [Disk(args.runtime, record, args.nbd_prefix, args.primary) for record in args.volumes]
    expected = {target: (item[0], item[1]) for target, item in stored.items()}
    if len(plans) != len(stored) or {d.target: (d.path, d.format) for d in plans} != expected:
        raise ReleaseError("live FT plan does not match every released Cloud volume")
    return plans, receipt


def verify_roots(primary, disks, definition, clean=False):
    graph, nodes = primary.graph(), named_nodes(primary)
    roots = {disk.verify(graph, nodes) for disk in disks}
    if clean and roots != {disk.base for disk in disks}:
        raise ReleaseError("released FT disk graph is not standalone")
    xml = ET.fromstring(definition)
    firmware = {f"/machine/system.flash{index}": xml.findtext(f"os/{element}")
                for index, element in enumerate(("loader", "nvram"))}
    live = set()
    for disk in primary.qmp("query-block"):
        inserted = disk.get("inserted")
        if not inserted or disk.get("removable"):
            continue
        pflash = firmware.get(disk.get("qdev"))
        if pflash and inserted.get("drv") == "qcow2" and inserted.get("image", {}).get("filename") == pflash:
            continue
        live.add(inserted["node-name"])
    if roots != live:
        raise ReleaseError("live FT plan does not cover all guest disks")


def verify_released(args, primary):
    receipt = load_receipt(args, primary)
    if primary.qmp("query-status").get("status") != "running" or primary.qmp("query-colo-status").get("mode") != "none":
        raise ReleaseError("the released FT VM is not running independently")
    if primary.qmp("query-jobs") or primary.qmp("query-block-jobs"):
        raise ReleaseError("the released FT VM has unfinished storage jobs")
    nodes = named_nodes(primary)
    graph = primary.graph()
    # Only validated krbd parents can keep their local transport after release.
    local = {child for root in graph.roots if root.startswith("ftctl-primary-parent-")
             for child in graph.children(root, "file")}
    if any(node.get("drv") in {"quorum", "replication"} or
           (node.get("drv") == "nbd" and name not in local)
           for name, node in nodes.items()):
        raise ReleaseError("the released FT VM still has a replication graph")
    expected = source_disks(receipt["definition"], primary.name, receipt["identity"]["uuid"])
    disks = [Disk(args.receipt.parent, f"{target}|{path}|{fmt}", args.nbd_prefix, args.primary)
             for target, (path, fmt, _) in expected.items()]
    verify_roots(primary, disks, receipt["definition"], clean=True)


def restore_unused_graph(primary, prepared):
    # No guest writes can have reached these temporary graphs during attachment.
    for disk in reversed(prepared):
        graph = primary.graph()
        if disk.colo in graph.roots:
            if graph.children(disk.active, "backing"):
                primary.qmp("blockdev-reopen", options=[dict(overlay_options(disk), backing=None)])
            pivot(primary, disk.base, disk.colo, f"ftctl-live-undo-{disk.target}")
        for node in (disk.colo, disk.active, f"{disk.active}-file"):
            if node in named_nodes(primary):
                primary.qmp("blockdev-del", **{"node-name": node})
        disk.active_path.unlink(missing_ok=True)


def attach(args, primary):
    disks, receipt = trusted_disks(args, primary)
    colo = primary.qmp("query-colo-status")
    permitted = {"primary", "none"} if receipt.get("live_cutback") else {"primary"}
    if colo.get("mode") != "none" or colo.get("last-mode") not in permitted:
        raise ReleaseError("a previously released original is required for live reprotection")
    verify_roots(primary, disks, receipt["definition"], clean=True)
    owner = Path(f"/proc/{receipt['identity']['pid']}").stat()
    nodes = named_nodes(primary)
    if any(nodes.keys() & {disk.colo, disk.active, f"{disk.active}-file", disk.nbd, disk.pivot} for disk in disks):
        raise ReleaseError("released original still has FT block nodes")
    prepared = []
    paused = False
    try:
        for disk in disks:
            if disk.active_path.exists() or disk.active_path.is_symlink():
                raise ReleaseError(f"{disk.target}: live overlay must start in a new generation")
            command("qemu-img", "create", "-q", "-f", "qcow2", str(disk.active_path),
                    str(nodes[disk.base]["image"]["virtual-size"]))
            prepared.append(disk)
            os.chown(disk.active_path, owner.st_uid, owner.st_gid)
        primary.pause()
        paused = True
        for disk in disks:
            options = overlay_options(disk)
            primary.qmp("blockdev-add", **options)
            primary.qmp("blockdev-add", driver="quorum", **{
                "node-name": disk.colo, "read-pattern": "fifo", "vote-threshold": 1, "children": [disk.active]})
            pivot(primary, disk.colo, disk.base, f"ftctl-live-pivot-{disk.target}")
            primary.qmp("blockdev-reopen", options=[dict(options, backing=disk.base)])
        verify_roots(primary, disks, receipt["definition"])
    except BaseException:
        restore_unused_graph(primary, prepared)
        if paused:
            verify_roots(primary, disks, receipt["definition"], clean=True)
            primary.qmp("cont")
        raise
    print("xcolo_live_primary_pivot_verified")


def verify_cutback_attach(args, primary):
    """Read-only recovery probe after a lost attach completion."""
    disks, receipt = trusted_disks(args, primary)
    if receipt.get("live_cutback") is not True or primary.qmp("query-colo-status").get("mode") != "none":
        raise ReleaseError("not an independent live cutback")
    if (primary.qmp("query-status").get("status") not in {"running", "paused"}
            or primary.qmp("query-jobs") or primary.qmp("query-block-jobs") or primary.qmp("query-block-exports")):
        raise ReleaseError("cutback guest or disks are busy")
    verify_roots(primary, disks, receipt["definition"])
    graph = primary.graph()
    if any(d.colo not in graph.roots or graph.children(d.colo, "children.1") for d in disks):
        raise ReleaseError("cutback overlays are partial or already replicating")


def resume(args, primary):
    disks, receipt = trusted_disks(args, primary)
    verify_roots(primary, disks, receipt["definition"])
    if primary.qmp("query-status").get("status") == "paused":
        primary.qmp("cont")


def verify_unattached_replicas(primary, disks):
    graph = primary.graph()
    nodes = named_nodes(primary)
    for disk in disks:
        if graph.children(disk.colo, "children.1") or nodes[disk.nbd].get("drv") != "nbd":
            raise ReleaseError(f"{disk.target}: expected an unattached replica export")


def attach_replicas(primary, disks):
    for disk in disks:
        primary.qmp("x-blockdev-change", parent=disk.colo, node=disk.nbd)
    graph = primary.graph()
    if any(graph.children(disk.colo, "children.1") != {disk.nbd} for disk in disks):
        raise ReleaseError("replica children are unconfirmed after synchronization")


def bound_compare_wait(primary):
    path = "/objects/comp0"
    # A non-matching output should request an earlier COLO checkpoint.
    # QEMU still releases queued output through its checkpoint protocol.
    limits_ms = {"compare_timeout": 180, "expired_scan_cycle": 50}
    properties = {item["name"] for item in primary.qmp("qom-list", path=path)}
    if not limits_ms.keys() <= properties:
        return
    actual = {}
    for name, limit in limits_ms.items():
        current = primary.qmp("qom-get", path=path, property=name)
        if current > limit:
            primary.qmp("qom-set", path=path, property=name, value=limit)
            current = primary.qmp("qom-get", path=path, property=name)
            if current != limit:
                raise ReleaseError(f"COLO comparator {name} did not adopt its limit")
        actual[name] = current
    print("xcolo_live_compare_timeout_ms={compare_timeout} "
          "xcolo_live_compare_scan_ms={expired_scan_cycle}".format(**actual), flush=True)


def require_live_channels(primary):
    channels = {ch["label"]: ch.get("filename", "") for ch in primary.qmp("query-chardev")}
    for name in ("mirror0", "compare1"):
        endpoint = channels.get(name, "")
        if endpoint.startswith("disconnected:") or "<->" not in endpoint:
            raise ReleaseError(f"live COLO peer not connected: {name}")


def migrate(args, primary):
    disks, receipt = trusted_disks(args, primary)
    verify_roots(primary, disks, receipt["definition"])
    verify_unattached_replicas(primary, disks)
    bound_compare_wait(primary)
    filters = ("redire0", "m0", "redire1")
    enabled = []
    released = False
    migration_started = False
    mirrors = LiveMirrors(primary)
    primary.qmp("migrate-set-capabilities", capabilities=[
        {"capability": "pause-before-switchover", "state": True},
    ])
    # Keep more work in the non-disruptive precopy phase.
    downtime_limit = primary.qmp("query-migrate-parameters")["downtime-limit"]
    primary.qmp("migrate-set-parameters", **{"downtime-limit": min(downtime_limit, 75)})

    def at_boundary():
        state = primary.qmp("query-migrate").get("status")
        if state in {"failed", "cancelled", "completed", "colo"}:
            raise ReleaseError(f"COLO precopy did not reach its filter barrier: {state}")
        return state == "pre-switchover"

    try:
        for disk in disks:
            mirrors.start(f"ftctl-live-seed-{disk.target}", disk.colo, disk.nbd)
        mirrors.wait_ready(300)

        # Keep the original disk authoritative while RAM is copied. A slow
        # standby flush must not block guest writes during the precopy.
        migration_started = True
        primary.qmp("migrate", uri=args.migration_uri)
        wait_for(at_boundary, "COLO precopy did not reach its filter barrier", 180, interval=0.05)
        start = time.monotonic()
        if primary.qmp("query-status").get("running") is not False:
            raise ReleaseError("the guest is running at the COLO cutover barrier")
        require_live_channels(primary)
        mirrors.finish()
        attach_replicas(primary, disks)
        network_started = time.monotonic()
        print(f"xcolo_live_disk_barrier_ms={round(1000 * (network_started - start))}", flush=True)
        for name in filters:
            primary.qmp("qom-set", path=f"/objects/{name}", property="status", value="on")
            enabled.append(name)
        released = True
        primary.qmp("migrate-continue", state="pre-switchover")
        print(f"xcolo_live_network_barrier_ms={round(1000 * (time.monotonic() - network_started))}", flush=True)

        def resumed():
            state = primary.qmp("query-migrate").get("status")
            if state in {"failed", "cancelled", "completed"}:
                raise ReleaseError(f"COLO activation ended in {state}")
            return state == "colo" and primary.qmp("query-status").get("running") is True

        wait_for(resumed, "COLO source did not resume after the filter barrier", 45, interval=0.05)
        print(f"xcolo_live_initial_resume_ms={round(1000 * (time.monotonic() - start))}", flush=True)
    except BaseException:
        if not released:
            try:
                for name in reversed(enabled):
                    primary.qmp("qom-set", path=f"/objects/{name}", property="status", value="off")
            finally:
                if migration_started:
                    primary.qmp("migrate_cancel")
        raise
    finally:
        mirrors.abort()


def retire_unstarted_peer(args, primary):
    load_receipt(args, primary)
    xml = ET.parse(args.peer_definition).getroot()
    name = xml.findtext("name")
    uuid = xml.findtext("uuid")
    if not name or name == primary.name or not uuid:
        raise ReleaseError("standby identity is missing")
    peer = LiveDomain(args.peer_uri, name)
    if not peer.active():
        return
    if peer.uuid() != uuid:
        raise ReleaseError("staged standby identity does not match")
    mode = peer.qmp("query-colo-status")
    if (mode.get("mode") == "none" and mode.get("last-mode") == "none"
            and peer.qmp("query-status").get("status") == "inmigrate"):
        peer.virsh("destroy", name)
        if peer.active():
            raise ReleaseError("staged standby is still active")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("capture", "recover", "attach", "resume", "migrate", "retire-peer", "verify-released", "verify-cutback-attach"))
    parser.add_argument("primary")
    parser.add_argument("receipt", type=Path)
    parser.add_argument("definition", type=Path)
    parser.add_argument("--runtime", type=Path)
    parser.add_argument("--migration-uri")
    parser.add_argument("--peer-uri")
    parser.add_argument("--peer-definition", type=Path)
    parser.add_argument("--nbd-prefix", default="nbd0")
    parser.add_argument("--volume", action="append", dest="volumes", default=[])
    args = parser.parse_args()
    if not re.fullmatch(r"[A-Za-z0-9_.-]+", args.primary) or args.primary in {".", ".."}:
        raise ReleaseError("invalid FT VM name")
    primary = LiveDomain("qemu:///system", args.primary)
    operations = {"capture": capture, "recover": recover, "attach": attach, "resume": resume,
                  "migrate": migrate, "retire-peer": retire_unstarted_peer, "verify-released": verify_released,
                  "verify-cutback-attach": verify_cutback_attach}
    operations[args.action](args, primary)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupt_release)
    signal.signal(signal.SIGINT, interrupt_release)
    try:
        main()
    except (ReleaseError, ET.ParseError, KeyError, ValueError, OSError, subprocess.TimeoutExpired) as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
