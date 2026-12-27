"""Move a promoted Cloud FT guest back without rebooting its operating system."""

import argparse
from contextlib import ExitStack, contextmanager
from ipaddress import ip_address
import json
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
from xml.etree import ElementTree as ET

from xcolo_live import replace_file, source_disks
from xcolo_mirror import LiveMirrors
from xcolo_release import LiveDomain, ReleaseError, interrupt_release, process_identity, wait_for
from xcolo_shape import image_path

QEMU = "http://libvirt.org/schemas/domain/qemu/1.0"
ET.register_namespace("qemu", QEMU)
SCSI = re.compile(r"ftctl-colo-([a-z][a-z0-9]+)")
CHARS = {"mirror0", "compare0", "compare0-0", "compare1", "compare_out", "compare_out0"}
FILTERS = {"ftctl-ingress", "m0", "redire0", "redire1", "comp0"}


def argument(options, name):
    if options.startswith("{"):
        return json.loads(options).get(name)
    return next((item.split("=", 1)[1] for item in options.split(",") if item.startswith(name + "=")), None)


def incoming_definition(template, primary, uuid, disks):
    domain = ET.parse(template).getroot()
    if domain.findtext("name") != primary or domain.findtext("uuid") != uuid:
        raise ReleaseError("original startup XML identity differs from the protected guest")
    commandline = domain.find(f"{{{QEMU}}}commandline")
    if commandline is None:
        raise ReleaseError("original startup XML lacks the verified FT device topology")
    args = [arg.get("value") for arg in commandline if arg.tag == f"{{{QEMU}}}arg"]
    if any(arg is None for arg in args):
        raise ReleaseError("original startup arguments are incomplete")
    retained = []
    targets = set()
    index = 0
    while index < len(args):
        option = args[index]
        index += 1
        if option == "-S":
            continue
        if option == "-incoming" or not option.startswith("-") or index == len(args):
            raise ReleaseError("unexpected argument in the original startup definition")
        value = args[index]
        index += 1
        if option == "-blockdev":
            node = argument(value, "node-name") or ""
            if node.startswith(("ftctl-primary-active-", "ftctl-colo-")):
                continue
        if (option == "-chardev" and argument(value, "id") in CHARS
                or option == "-object" and argument(value, "id") in FILTERS):
            continue
        if option == "-device":
            drive = argument(value, "drive") or ""
            match = SCSI.fullmatch(drive)
            if match:
                target = match[1]
                if target in targets or target not in disks:
                    raise ReleaseError("original startup device does not match a registered disk")
                targets.add(target)
                if value.startswith("{"):
                    device = json.loads(value)
                    device["drive"] = f"ftctl-primary-parent-{target}"
                    value = json.dumps(device, separators=(",", ":"))
                else:
                    value = ",".join(f"drive=ftctl-primary-parent-{target}" if item == f"drive={drive}"
                                     else item for item in value.split(","))
        retained.extend((option, value))
    if targets != disks:
        raise ReleaseError("the destination is missing a registered guest disk")
    for arg in list(commandline):
        if arg.tag == f"{{{QEMU}}}arg":
            commandline.remove(arg)
    for value in [*retained, "-incoming", "defer"]:
        ET.SubElement(commandline, f"{{{QEMU}}}arg", value=value)
    return ET.tostring(domain, encoding="unicode")


def prepare_cutback_bridges(backup, incoming, net=Path("/sys/class/net")):
    """Recreate Mold VLANs removed when the last VM was fenced."""
    def bridges(xml):
        return {node.get("bridge") for node in ET.fromstring(xml).findall(
            "./devices/interface[@type='bridge']/source") if node.get("bridge")}

    required = bridges(incoming)
    if required != bridges(backup):
        raise ReleaseError("cutback bridge differs from registered definition")
    for bridge in sorted(required):
        if not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,14}", bridge):
            raise ReleaseError("invalid cutback bridge")
        match = re.fullmatch(r"br([a-zA-Z0-9_][a-zA-Z0-9_.-]*)-([1-9][0-9]{0,3})", bridge)
        root = net / bridge
        if not match or bridge.startswith("brvx-"):
            if not root.exists():
                raise ReleaseError(f"unmanaged cutback bridge missing: {bridge}")
            continue
        parent, tag = match.groups()
        if int(tag) > 4094 or not (net / parent).exists():
            if root.exists() and not (root / "ifalias").read_text().startswith("cloudstack:vlan:"):
                continue
            raise ReleaseError(f"unresolved VLAN parent: {bridge}")
        device = f"{parent}.{tag}"
        identity = f"cloudstack:vlan:{parent}:{tag}"
        if root.exists() and (root / "ifalias").read_text().strip() not in ("", identity):
            raise ReleaseError(f"cutback bridge owner mismatch: {bridge}")
        if not (root / "brif" / device).exists():
            script = next((Path("/usr/share") / package / "scripts/vm/network/vnet/modifyvlan.sh"
                           for package in ("mold-common", "cloudstack-common")
                           if (Path("/usr/share") / package / "scripts/vm/network/vnet/modifyvlan.sh").is_file()), None)
            if script is None:
                raise ReleaseError("Mold VLAN helper unavailable")
            subprocess.run([str(script), "-o", "add", "-v", tag, "-p", parent, "-b", bridge],
                           check=True, timeout=30)
            print(f"cutback_vlan_prepared={bridge}", flush=True)
        if (not (root / "brif" / device).exists()
                or (root / "ifalias").read_text().strip() not in ("", identity)
                or not all(int((net / name / "flags").read_text(), 16) & 1 for name in (device, bridge))):
            raise ReleaseError(f"VLAN not ready: {bridge}")


def storage_nodes(domain, records, side):
    graph = domain.graph()
    nodes = domain.qmp("query-block")
    selected = {}
    for target, original, original_format, replica, replica_format, size in records:
        path, fmt = (original, original_format) if side == "original" else (replica, replica_format)
        if target == "nvram":
            candidates = [node["inserted"] for node in nodes if node.get("qdev") == "/machine/system.flash1"
                          and "inserted" in node]
        else:
            expected = (f"ftctl-primary-parent-{target}" if side == "original" else f"ftctl-colo-{target}")
            candidates = [node["inserted"] for node in nodes if "inserted" in node and (
                node["inserted"].get("node-name") == expected or node.get("removable") is not True
                and image_path(node["inserted"].get("image", {}).get("filename", "")) == image_path(path))]
        if len(candidates) != 1:
            raise ReleaseError(f"{side} disk {target}: cannot identify the guest device")
        node = candidates[0]
        name = node.get("node-name")
        if name not in graph.roots or node.get("ro") is not False or node["image"]["virtual-size"] != int(size):
            raise ReleaseError(f"{side} disk {target}: invalid writable guest backend")
        if side == "original" or not name.startswith("ftctl-colo-"):
            filename = node["image"]["filename"]
            if (side == "original" and path.startswith("/dev/rbd/") and fmt == "raw"
                    and node.get("drv") == fmt and name == f"ftctl-primary-parent-{target}"
                    and filename.startswith("nbd+unix:")):
                from xcolo_krbd import verify
                try:
                    verify(path, filename, domain.name)
                except (ValueError, KeyError, OSError) as exc:
                    raise ReleaseError(f"unverified krbd receiver for {target}: {exc}") from exc
            elif node.get("drv") != fmt or image_path(filename) != image_path(path):
                raise ReleaseError(f"{side} disk {target}: storage path or format differs")
        if name in selected.values():
            raise ReleaseError(f"{side} disk {target}: duplicate writable guest backend")
        selected[target] = name
    writable = {disk["inserted"].get("node-name") for disk in nodes
                if disk.get("inserted", {}).get("ro") is False and not disk.get("removable")}
    if writable != set(selected.values()):
        raise ReleaseError(f"{side} migration plan does not cover every writable backend")
    return selected


def migration(domain):
    return domain.qmp("query-migrate").get("status", "none")


def running(domain):
    return domain.qmp("query-status").get("status") == "running"


def migration_ready(source):
    state = migration(source)
    if state in {"failed", "cancelled", "completed"}:
        raise ReleaseError(f"memory migration stopped before the disk barrier: {state}")
    return state == "pre-switchover"


def reserve_incoming_migration(destination, host):
    destination.qmp("migrate-incoming", uri=f"tcp:{host}:0")
    bound_port = None

    def listener_port():
        nonlocal bound_port
        addresses = destination.qmp("query-migrate").get("socket-address", [])
        for entry in addresses:
            data = entry.get("data", entry)
            port = data.get("port", "")
            if entry.get("type") == "inet" and data.get("host") == host and port.isdecimal() and int(port) >= 1024:
                bound_port = int(port)
                return True
        return False

    wait_for(listener_port, "QEMU did not report its bound reverse migration port", 8, interval=0.2)
    return bound_port


@contextmanager
def cutback_firewall(peer, ports):
    firewall = shutil.which("firewall-cmd")
    added = []
    try:
        if firewall and subprocess.run(["systemctl", "is-active", "--quiet", "firewalld"], timeout=10).returncode == 0:
            for port in ports:
                rule = f'rule family="ipv4" source address="{peer}/32" port port="{port}" protocol="tcp" accept'
                query = subprocess.run([firewall, "--quiet", "--query-rich-rule=" + rule], timeout=10)
                if query.returncode == 0:
                    continue
                setup = subprocess.run([firewall, "--quiet", "--add-rich-rule=" + rule, "--timeout=900"], timeout=10)
                if setup.returncode != 0:
                    raise ReleaseError(f"could not allow temporary cutback port {port} for the registered peer")
                added.append(rule)
        yield
    finally:
        for rule in added:
            try:
                subprocess.run([firewall, "--quiet", "--remove-rich-rule=" + rule], timeout=10)
            except subprocess.TimeoutExpired:
                # The temporary rule expires even if firewalld is unreachable during cleanup.
                pass


def transfer(source, destination, records, host, nbd, migration_port, timeout, allow_migration=None):
    mirrors = LiveMirrors(source)
    exports = False
    clients = []
    started = False
    continued = False
    try:
        targets = storage_nodes(destination, records, "original")
        sources = storage_nodes(source, records, "replica")
        destination.qmp("nbd-server-start", addr={"type": "inet", "data": {"host": host, "port": str(nbd)}})
        exports = True
        for target in targets:
            export = f"ftctl-cutback-{target}"
            destination.qmp("block-export-add", type="nbd", id=export, name=export,
                            **{"node-name": targets[target], "writable": True})
            node = f"{export}-nbd"
            source.qmp("blockdev-add", driver="nbd", server={"type": "inet", "host": host, "port": str(nbd)},
                       export=export, **{"node-name": node})
            clients.append(node)
            mirrors.start(export, sources[target], node)
        mirrors.wait_ready(timeout)
        if allow_migration is not None:
            allow_migration()
        if not running(source):
            raise ReleaseError("unexpected loss of the promoted guest during the live disk copy")
        print("live_cutback_disk_mirrors_ready", flush=True)
        source.qmp("migrate-set-capabilities", capabilities=[
            {"capability": "x-colo", "state": False},
            {"capability": "pause-before-switchover", "state": True},
        ])
        source.qmp("migrate-set-parameters", **{"downtime-limit": 75})
        source.qmp("migrate", uri=f"tcp:{host}:{migration_port}")
        started = True
        wait_for(lambda: migration_ready(source), "memory migration did not reach the disk barrier", timeout, interval=0.1)
        if source.qmp("query-status")["running"]:
            raise ReleaseError("source vCPUs are still running at the final disk barrier")
        mirrors.finish()
        # The concluded jobs have flushed all writes. Their unused NBD
        # clients can stay connected until the paused old process is retired.
        continued = True
        source.qmp("migrate-continue", state="pre-switchover")

        def transferred():
            state = migration(source)
            if state in {"failed", "cancelled"}:
                raise ReleaseError(f"live cutback ended in {state}")
            return state == "completed" and not source.qmp("query-status")["running"] and running(destination)

        wait_for(transferred, "destination authority is unconfirmed", 45, interval=0.1)
    except BaseException:
        # After releasing the barrier, never resume the source or destroy the
        # destination unless its guest is proven never to have run.
        if continued:
            print("live_cutback_authority_unconfirmed", file=sys.stderr)
            raise
        if started:
            source.qmp("migrate_cancel")
            wait_for(lambda: migration(source) in {"cancelled", "failed", "none"},
                     "cannot cancel memory precopy", 30, interval=0.1)
        try:
            mirrors.abort()
            for node in clients:
                source.qmp("blockdev-del", **{"node-name": node})
        finally:
            if exports:
                destination.qmp("nbd-server-stop")
            if destination.active() and not destination.qmp("query-status")["running"]:
                destination.virsh("destroy", destination.name)
            if not destination.active() and not running(source):
                source.qmp("cont")
        raise

    stats = source.qmp("query-migrate")
    print(f"live_cutback_migration_downtime_ms={stats.get('downtime', 'unavailable')}", flush=True)
    # A completed precopy leaves the source stopped. Retire that process before
    # releasing the old VM fence or attempting to provision another replica.
    try:
        if source.active():
            source.virsh("destroy", source.name)
    finally:
        destination.qmp("nbd-server-stop")
    if source.active():
        raise ReleaseError("old promoted process is still present")
    print("live_cutback_authority_transferred", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("primary")
    parser.add_argument("secondary")
    parser.add_argument("peer_uri")
    parser.add_argument("backup", type=Path)
    parser.add_argument("template", type=Path)
    parser.add_argument("incoming", type=Path)
    parser.add_argument("receipt", type=Path)
    parser.add_argument("plan", type=Path)
    parser.add_argument("host")
    parser.add_argument("nbd", type=int)
    parser.add_argument("peer_host")
    parser.add_argument("timeout", type=int)
    args = parser.parse_args()
    if args.primary == args.secondary or any(not re.fullmatch(r"[A-Za-z0-9_-]+", name)
                                             for name in (args.primary, args.secondary)):
        raise ReleaseError("invalid FT VM names")
    if (ip_address(args.host).version != 4 or ip_address(args.peer_host).version != 4
            or args.host == args.peer_host or not 1024 <= args.nbd <= 65535):
        raise ReleaseError("live cutback requires distinct IPv4 endpoints and a reserved NBD port")
    source, destination = LiveDomain(args.peer_uri, args.secondary), LiveDomain("qemu:///system", args.primary)
    uuid = source.uuid()
    records = [tuple(line.split("|")) for line in args.plan.read_text().splitlines()]
    guest_disks = {record[0] for record in records if record[0] != "nvram"}
    backup = args.backup.read_text()
    if destination.active() or not running(source) or not guest_disks or len(records) != len({record[0] for record in records}):
        raise ReleaseError("cutback requires one running promoted guest and distinct registered disks")
    if source.qmp("query-colo-status").get("mode") != "none":
        raise ReleaseError("cannot migrate a guest which is still participating in COLO")
    original_disks = source_disks(backup, args.primary, uuid)
    if original_disks.keys() != guest_disks or any(
        (image_path(original_disks[target][0]), original_disks[target][1]) != (image_path(path), fmt)
        for target, path, fmt, *_ in records if target != "nvram"
    ):
        raise ReleaseError("verified failback volumes differ from the original Cloud definition")
    replace_file(args.incoming, incoming_definition(args.template, args.primary, uuid, guest_disks))
    prepare_cutback_bridges(backup, args.incoming.read_text())
    destination.virsh("create", str(args.incoming))
    if destination.uuid() != uuid:
        raise ReleaseError("destination startup returned an unexpected domain identity")
    state = destination.qmp("query-status")
    if state.get("status") != "inmigrate":
        if state.get("running") is False and state.get("status") == "prelaunch":
            destination.virsh("destroy", destination.name)
        raise ReleaseError("destination did not start as a passive migration receiver")
    with ExitStack() as resources:
        try:
            migration_port = reserve_incoming_migration(destination, args.host)
            resources.enter_context(cutback_firewall(args.peer_host, (args.nbd,)))
        except BaseException:
            # No migration command has reached the promoted VM at this point.
            if destination.active() and destination.qmp("query-status").get("status") == "inmigrate":
                destination.virsh("destroy", destination.name)
            raise
        print(f"live_cutback_migration_listener_port={migration_port}", flush=True)
        # Start the temporary migration rule's lifetime only after disk precopy.
        def allow_migration():
            resources.enter_context(cutback_firewall(args.peer_host, (migration_port,)))

        transfer(source, destination, records, args.host, args.nbd, migration_port,
                 args.timeout, allow_migration)
    replace_file(args.receipt, json.dumps({
        "identity": process_identity(destination), "definition": backup, "live_cutback": True,
    }))


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupt_release)
    signal.signal(signal.SIGINT, interrupt_release)
    try:
        main()
    except (ReleaseError, KeyError, ValueError, OSError, subprocess.TimeoutExpired) as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
