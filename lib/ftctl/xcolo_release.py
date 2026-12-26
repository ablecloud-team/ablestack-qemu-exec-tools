"""Consolidate a live Mold FT primary without using the replica disk."""

import argparse
import json
import os
from pathlib import Path
from xml.etree import ElementTree
import re
import signal
import subprocess
import sys
import time


def frontend_drive(value):
    # The online cutback starts with the standalone parent. The block graph
    # validators independently confirm that the guest now uses the COLO root.
    return re.sub(r"^ftctl-primary-parent-([a-z][a-z0-9]+)$", r"ftctl-colo-\1", value)


class ReleaseError(Exception):
    pass


def command(*args, timeout=20):
    result = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
    if result.returncode:
        raise ReleaseError(result.stderr.strip() or args[0])
    return result.stdout.strip()


class Domain:
    def __init__(self, uri, name):
        self.uri = uri
        self.name = name

    def virsh(self, action, *args):
        return command("virsh", "-c", self.uri, action, *args)

    def qmp(self, execute, **arguments):
        request = json.dumps({"execute": execute, "arguments": arguments})
        response = json.loads(self.virsh("qemu-monitor-command", self.name, request))
        if "error" in response:
            raise ReleaseError(f"{execute}: {response['error'].get('desc', 'QMP failed')}")
        return response["return"]

    def active(self):
        return self.name in self.virsh("list", "--name").splitlines()

    def uuid(self):
        return self.virsh("domuuid", self.name)

    def pause(self):
        if self.qmp("query-status").get("status") != "running":
            raise ReleaseError("primary is not running")
        self.qmp("stop")

    def graph(self):
        return BlockGraph(self.qmp("x-debug-query-block-graph"))


class LiveDomain(Domain):
    """Reuse one libvirt connection during time-sensitive guest transitions."""

    def __init__(self, uri, name):
        super().__init__(uri, name)
        self.connection = None
        try:
            import libvirt
            import libvirt_qemu
        except ImportError:
            self.libvirt = None
        else:
            self.libvirt = libvirt
            self.libvirt_qemu = libvirt_qemu

    def qmp(self, execute, **arguments):
        if self.libvirt is None:
            return super().qmp(execute, **arguments)
        try:
            if self.connection is None:
                self.connection = self.libvirt.open(self.uri)
            domain = self.connection.lookupByName(self.name)
            request = json.dumps({"execute": execute, "arguments": arguments})
            response = json.loads(self.libvirt_qemu.qemuMonitorCommand(domain, request, 0))
        except self.libvirt.libvirtError as error:
            raise ReleaseError(f"{execute}: {error}") from error
        if "error" in response:
            raise ReleaseError(f"{execute}: {response['error'].get('desc', 'QMP failed')}")
        return response["return"]


def process_identity(domain):
    pid = int(Path(f"/run/libvirt/qemu/{domain.name}.pid").read_text().strip())
    start = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[19]
    return {"uuid": domain.uuid(), "pid": pid, "start": start,
            "boot": Path("/proc/sys/kernel/random/boot_id").read_text().strip()}


class BlockGraph:
    def __init__(self, response):
        ids = {node["id"]: node["name"] for node in response["nodes"]}
        self.links = {(ids[edge["parent"]], edge["name"], ids[edge["child"]])
                      for edge in response["edges"]}
        self.roots = {child for _, name, child in self.links if name == "root"}

    def children(self, node, edge):
        return {child for parent, name, child in self.links if parent == node and name == edge}

    def incoming(self, node):
        return {(parent, name) for parent, name, child in self.links if child == node}


def wait_for(probe, description, timeout, interval=1):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if probe():
            return
        time.sleep(interval)
    raise ReleaseError(description)


def named_nodes(domain):
    return {node["node-name"]: node for node in domain.qmp("query-named-block-nodes")
            if "node-name" in node}


def active_colo_primary(domain, allow_initial=False):
    status = domain.qmp("query-colo-status")
    if status.get("mode") == "primary":
        return True
    previous = {"primary", "none"} if allow_initial else {"primary"}
    if status.get("mode") == "none" and status.get("last-mode") in previous:
        return False
    raise ReleaseError("primary COLO authority is unconfirmed")


def primary_checkpoint_complete(domain):
    status = domain.qmp("query-status").get("status")
    if status == "running":
        return True
    if status == "colo":
        active_colo_primary(domain)
        return False
    raise ReleaseError("primary is not running")


def passive_peer(domain, expected_uuids, disks):
    if not domain.active():
        return False
    if domain.uuid() not in expected_uuids or domain.qmp("query-colo-status").get("mode") != "secondary":
        raise ReleaseError("peer is active or its passive COLO role is unconfirmed")
    nodes = named_nodes(domain)
    graph = domain.graph()
    for disk in disks:
        for layer in ("active", "hidden"):
            filenames = {nodes.get(node, {}).get("image", {}).get("filename")
                         for node in graph.children(f"ftctl-{layer}-{disk.target}", "file")}
            if filenames != {str(disk.active_path.parent / f"secondary-{layer}-{disk.target}.qcow2")}:
                raise ReleaseError(f"{disk.target}: passive peer generation is unconfirmed")
    return True


class Disk:
    def __init__(self, directory, record, nbd_prefix, vm=None):
        self.vm = vm
        target, self.path, self.format = record.split("|")
        if not re.fullmatch(r"[a-zA-Z0-9_-]{1,10}", target):
            raise ReleaseError("invalid FT disk target")
        self.target = target
        self.colo = f"ftctl-colo-{target}"
        self.active = f"ftctl-primary-active-{target}"
        self.base = f"ftctl-primary-parent-{target}"
        self.nbd = f"{nbd_prefix}-{target}"
        self.pivot = f"ftctl-release-{target}"
        self.active_path = directory / f"primary-active-{target}.qcow2"
        self.pivot_path = directory / f"release-pivot-{target}.qcow2"
        self.job = f"ftctl-release-commit-{target}"

    def verify(self, graph, nodes):
        roots = graph.roots & {self.colo, self.pivot, self.base}
        if len(roots) != 1 or self.base not in nodes:
            raise ReleaseError(f"{self.target}: unexpected guest disk graph")
        root = next(iter(roots))
        base = nodes[self.base]
        if base.get("drv") != self.format:
            raise ReleaseError(f"{self.target}: original volume format is unconfirmed")
        backend = base.get("image", {}).get("filename", "")
        if self.path.startswith("/dev/rbd/"):
            spec = self.path[len("/dev/rbd/"):].lstrip("/")
            children = graph.children(self.base, "file")
            adapters = [nodes[name] for name in children if nodes.get(name, {}).get("drv") == "nbd"]
            if adapters:
                from xcolo_krbd import verify
                if not self.vm or len(children) != 1:
                    raise ReleaseError("krbd file child is ambiguous")
                try:
                    verify(self.path, adapters[0]["image"]["filename"], self.vm)
                except (KeyError, OSError, ValueError, TypeError) as exc:
                    raise ReleaseError("krbd writer identity unconfirmed") from exc
                backend = f"rbd:{spec}"
            elif backend.startswith("json:"):
                image = json.loads(backend[5:]).get("file", {})
                backend = f"rbd:{image.get('pool')}/{image.get('image')}" if image.get("driver") == "rbd" else ""
            if backend != f"rbd:{spec}":
                raise ReleaseError(f"{self.target}: original RBD image is unconfirmed")
        else:
            files = {nodes.get(node, {}).get("image", {}).get("filename")
                     for node in graph.children(self.base, "file")}
            if files != {self.path}:
                raise ReleaseError(f"{self.target}: original volume path is unconfirmed")
        if root == self.colo and graph.children(self.colo, "children.0") != {self.active}:
            raise ReleaseError(f"{self.target}: source overlay is no longer authoritative")
        if root != self.base and graph.children(self.active, "backing") != {self.base}:
            raise ReleaseError(f"{self.target}: original volume is not the overlay backing")
        if root == self.pivot and graph.children(self.pivot, "backing") not in ({self.colo}, {self.active}):
            raise ReleaseError(f"{self.target}: unexpected release overlay backing")
        if self.colo in nodes:
            nbd_links = graph.children(self.colo, "children.1")
            if nbd_links - {self.nbd} or any(
                    parent == self.colo and edge not in {"children.0", "children.1"}
                    for parent, edge, _ in graph.links):
                raise ReleaseError(f"{self.target}: unexpected COLO replica child")
        if self.active in nodes:
            image = nodes.get(f"{self.active}-file", {}).get("image", {})
            if image.get("filename") != str(self.active_path):
                raise ReleaseError(f"{self.target}: source overlay belongs to another generation")
        if self.pivot in nodes:
            image = nodes.get(f"{self.pivot}-file", {}).get("image", {})
            if image.get("filename") != str(self.pivot_path):
                raise ReleaseError(f"{self.target}: release overlay belongs to another generation")
        return root

    def point_to_authoritative_overlay(self, domain, graph, nodes, owner):
        root = self.verify(graph, nodes)
        if root == self.base:
            return
        options = {
            "driver": "qcow2",
            "node-name": self.pivot,
            "file": {
                "driver": "file", "node-name": f"{self.pivot}-file",
                "filename": str(self.pivot_path),
            },
        }
        if root == self.colo:
            if self.pivot not in nodes:
                if self.pivot_path.is_symlink():
                    raise ReleaseError(f"{self.target}: unexpected release overlay")
                if not self.pivot_path.exists():
                    size = nodes[self.active]["image"]["virtual-size"]
                    command("qemu-img", "create", "-q", "-f", "qcow2", str(self.pivot_path), str(size))
                    os.chown(self.pivot_path, owner, -1)
                domain.qmp("blockdev-add", **options)
            domain.qmp("blockdev-snapshot", node=self.colo, overlay=self.pivot)
        if domain.graph().children(self.pivot, "backing") != {self.active}:
            domain.qmp("blockdev-reopen", options=[dict(options, backing=self.active)])
        self.verify(domain.graph(), named_nodes(domain))

    def commit(self, domain, timeout):
        if self.base not in domain.graph().roots:
            jobs = {job["device"]: job for job in domain.qmp("query-block-jobs")}
            if self.job not in jobs:
                domain.qmp("block-commit", device=self.pivot,
                           **{"base-node": self.base, "job-id": self.job})

            def ready():
                for job in domain.qmp("query-block-jobs"):
                    if job["device"] == self.job:
                        if job.get("io-status") != "ok":
                            raise ReleaseError(f"{self.target}: original disk commit failed")
                        return job.get("ready")
                raise ReleaseError(f"{self.target}: original disk commit disappeared")

            wait_for(ready, f"{self.target}: original disk commit is pending", timeout)
            domain.qmp("job-complete", id=self.job)
        if self.base not in domain.graph().roots:
            raise ReleaseError(f"{self.target}: original disk pivot could not be verified")

    def retire_nodes(self, domain):
        for name in (self.pivot, self.colo, self.active, f"{self.active}-file", self.nbd):
            if name in named_nodes(domain):
                if domain.graph().incoming(name):
                    raise ReleaseError(f"{self.target}: {name} remains in use")
                domain.qmp("blockdev-del", **{"node-name": name})

    def remove_files(self):
        for image in (self.active_path, self.pivot_path):
            image.unlink(missing_ok=True)


def retire_network(domain):
    filters = {
        "m0": "child<filter-mirror>",
        "redire0": "child<filter-redirector>",
        "redire1": "child<filter-redirector>",
        "comp0": "child<colo-compare>",
    }
    objects = {item["name"]: item["type"] for item in domain.qmp("qom-list", path="/objects")}
    for name, expected_type in filters.items():
        if name in objects:
            if objects[name] != expected_type:
                raise ReleaseError(f"{name}: unexpected COLO network object type")
            domain.qmp("object-del", id=name)
    channel_ids = {"mirror0", "compare1", "compare0", "compare0-0", "compare_out", "compare_out0"}
    for channel in domain.qmp("query-chardev"):
        label = channel["label"]
        if label in channel_ids:
            if not channel["filename"].removeprefix("disconnected:").startswith("tcp:"):
                raise ReleaseError(f"{label}: unexpected COLO channel type")
            domain.qmp("chardev-remove", id=label)
    remaining = {item["label"] for item in domain.qmp("query-chardev")} & channel_ids
    if remaining:
        raise ReleaseError("COLO network channels remain active")


def interrupt_release(signum, _frame):
    raise ReleaseError(f"FT release interrupted by signal {signum}")



def release(primary, peer, peer_uuid, disks, timeout, allow_initial=False):
    if primary.uri != "qemu:///system":
        raise ReleaseError("primary release requires the local libvirt connection")
    expected_uuids = {primary.uuid(), peer_uuid}
    nodes = named_nodes(primary)
    graph = primary.graph()
    roots = {disk.verify(graph, nodes) for disk in disks}
    xml = ElementTree.fromstring(primary.virsh("dumpxml", primary.name))
    firmware_paths = {
        "/machine/system.flash0": xml.findtext("os/loader"),
        "/machine/system.flash1": xml.findtext("os/nvram"),
    }
    inserted = set()
    for disk in primary.qmp("query-block"):
        storage = disk.get("inserted")
        if not storage or disk.get("removable"):
            continue
        firmware = firmware_paths.get(disk.get("qdev"))
        if firmware and storage.get("drv") == "qcow2" and storage.get("image", {}).get("filename") == firmware:
            continue
        inserted.add(storage["node-name"])
    if roots != inserted:
        raise ReleaseError("release disk plan does not cover all live writable disks")
    wait_for(lambda: primary_checkpoint_complete(primary), "primary COLO checkpoint is still active", 10)
    passive_peer(peer, expected_uuids, disks)
    if active_colo_primary(primary, allow_initial):
        primary.qmp("x-colo-lost-heartbeat")
        wait_for(lambda: not active_colo_primary(primary, allow_initial) and primary_checkpoint_complete(primary),
                 "primary COLO exit is pending", 20)
    passive_peer(peer, expected_uuids, disks)
    # Switch the primary NIC back to its regular path before retiring the peer or
    # waiting for disk commits. A compare filter must not wait on an offline peer.
    retire_network(primary)

    if any(disk.base not in graph.roots for disk in disks):
        pid = int(Path(f"/run/libvirt/qemu/{primary.name}.pid").read_text().strip())
        owner = Path(f"/proc/{pid}").stat().st_uid
        primary.pause()
        try:
            for disk in disks:
                disk.point_to_authoritative_overlay(primary, primary.graph(), named_nodes(primary), owner)
                if disk.colo in named_nodes(primary):
                    if primary.graph().incoming(disk.colo):
                        raise ReleaseError(f"{disk.target}: COLO quorum remained attached")
                    primary.qmp("blockdev-del", **{"node-name": disk.colo})
        finally:
            if primary.qmp("query-status").get("status") == "paused":
                primary.qmp("cont")

    for disk in disks:
        disk.commit(primary, timeout)
    for disk in disks:
        disk.retire_nodes(primary)
    if primary.qmp("query-status").get("status") != "running":
        raise ReleaseError("primary availability could not be confirmed")
    if passive_peer(peer, expected_uuids, disks):
        peer.virsh("destroy", peer.name)
    if peer.active():
        raise ReleaseError("passive peer retirement could not be confirmed")

    for disk in disks:
        disk.remove_files()
    print("xcolo_primary_pivot_verified")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("primary")
    parser.add_argument("peer_uri")
    parser.add_argument("peer")
    parser.add_argument("peer_uuid")
    parser.add_argument("runtime", type=Path)
    parser.add_argument("timeout", type=int)
    parser.add_argument("nbd_prefix")
    parser.add_argument("volumes", nargs="+")
    parser.add_argument("--cutback-receipt", type=Path)
    args = parser.parse_args()
    if not re.fullmatch(r"[A-Za-z0-9_.-]+", args.primary) or args.primary in {".", ".."}:
        raise ReleaseError("invalid FT VM name")
    if not re.fullmatch(r"[A-Za-z0-9_.-]+", args.peer) or args.primary == args.peer:
        raise ReleaseError("invalid passive peer domain name")
    if not re.fullmatch(r"[A-Za-z0-9_.-]{1,17}", args.nbd_prefix):
        raise ReleaseError("invalid FT NBD node prefix")
    if not re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", args.peer_uuid):
        raise ReleaseError("invalid passive peer UUID")
    directory = args.runtime
    if not directory.is_dir() or directory.resolve() != directory.absolute():
        raise ReleaseError("overlay generation runtime path is invalid")
    if not directory.name.startswith(f"protect-{args.primary}-"):
        raise ReleaseError("overlay generation does not belong to the primary VM")
    disks = [Disk(directory, record, args.nbd_prefix, args.primary) for record in args.volumes]
    if len(disks) != len({disk.target for disk in disks}):
        raise ReleaseError("duplicate FT disk targets")
    primary = Domain("qemu:///system", args.primary)
    allow_initial = False
    if args.cutback_receipt:
        receipt = json.loads(args.cutback_receipt.read_text())
        if receipt.get("live_cutback") is not True or receipt["identity"] != process_identity(primary):
            raise ReleaseError("fresh primary process identity is unconfirmed")
        allow_initial = True
    release(primary, Domain(args.peer_uri, args.peer), args.peer_uuid, disks, args.timeout, allow_initial)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupt_release)
    signal.signal(signal.SIGINT, interrupt_release)
    try:
        main()
    except (ReleaseError, KeyError, ValueError, OSError, subprocess.TimeoutExpired) as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
