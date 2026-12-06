# ---------------------------------------------------------------------
# Copyright 2026 ABLECLOUD
# 
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
# ---------------------------------------------------------------------
"""Observe a cloud-managed FT source and retain its crash fence across reboots."""
"""Boot the committed volumes of a fenced, promoted COLO replica."""

import argparse
import fcntl
import json
import logging
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from xml.etree import ElementTree as ET

from xcolo_incident import read_record, write_record, STATE, boot_id
from xcolo_release import Domain, ReleaseError, command
from xcolo_live import process_identity


QEMU_XML = "{http://libvirt.org/schemas/domain/qemu/1.0}"
NVRAM = Path("/var/lib/libvirt/qemu/nvram")
ALLOWED_RBD = re.compile(r"/dev/rbd/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)\Z")


def canonical_uuid(value):
    return str(uuid.UUID(value))


def check_source(name, receipt):
    from xcolo_incident import state_path

    state = read_record(state_path(name))
    proof = receipt["fence"]
    if (proof.get("state") != "vm_stopped_fenced" or not state.get("fenced")
            or state.get("generation") != receipt.get("generation")
            or state.get("vm_uuid") != receipt.get("secondary_uuid")
            or state.get("host_uuid") != receipt.get("source_host_uuid")
            or state.get("fence_id") != proof.get("fence_id") or state.get("boot_id") != boot_id()):
        raise ReleaseError("source VM fence is not confirmed for this protection generation")
    active = command("virsh", "-c", "qemu:///system", "list", "--uuid")
    if state["vm_uuid"] in active.split():
        raise ReleaseError("original VM is still active")


def volume_plan(plan):
    volumes = {}
    for record in plan.split(";"):
        target, original, _, _, path = record.split("|")
        if (not re.fullmatch(r"[a-z][a-z0-9]*", target) or target in volumes or original == path
                or not path.startswith("/") or Path(path) == Path("/") or ".." in Path(path).parts):
            raise ReleaseError("invalid registered standby disk map")
        volumes[target] = path
    if not volumes or len(set(volumes.values())) != len(volumes):
        raise ReleaseError("duplicate or missing registered standby disks")
    return volumes


def same_path(observed, expected):
    return isinstance(observed, str) and observed.startswith("/") and Path(observed).resolve() == Path(expected).resolve()


def committed_volumes(domain, plan, cold=False):
    role = domain.qmp("query-colo-status")
    if role.get("mode") != "none" or (not cold and role.get("last-mode") != "secondary"):
        raise ReleaseError("target is not a promoted standby")
    if domain.qmp("query-block-jobs"):
        raise ReleaseError("replica disks are busy")
    nodes = {item.get("node-name"): item for item in domain.qmp("query-named-block-nodes")}
    block = [item for item in domain.qmp("query-block")
             if item.get("inserted") and not item["inserted"].get("ro") and not item.get("removable")
             and item.get("qdev") != "/machine/system.flash1"]
    roots = {item["inserted"]["node-name"] for item in block}
    nvram = [item["inserted"] for item in domain.qmp("query-block") if item.get("qdev") == "/machine/system.flash1"]
    checked = {}
    if cold:
        xml = ET.fromstring(domain.virsh("dumpxml", domain.name))
        disks = {disk.find("target").get("dev"): disk for disk in xml.findall("devices/disk")
                 if disk.get("device") == "disk"}
        if disks.keys() != plan.keys() or len(block) != len(plan):
            raise ReleaseError("cold standby disk inventory changed")
        for target, path in plan.items():
            source = disks[target].find("source")
            fmt = disks[target].find("driver").get("type")
            size = next((item["inserted"].get("image", {}).get("virtual-size") for item in block
                         if same_path(item["inserted"].get("file"), path) or
                         same_path(item["inserted"].get("image", {}).get("filename"), path)), None)
            if (source is None or not any(same_path(source.get(attr), path) for attr in ("file", "dev"))
                    or not isinstance(size, int) or size <= 0):
                raise ReleaseError(f"cold standby disk {target} differs from the registered replica")
            checked[target] = {"path": path, "format": fmt, "size": size}
        return checked, nvram

    if roots != {"ftctl-colo-" + target for target in plan}:
        raise ReleaseError("the registered replica disks do not cover the live writable graph")
    for target, path in plan.items():
        node = nodes["ftctl-childs-" + target]
        backing = json.loads(node["file"].removeprefix("json:"))
        if backing.get("driver") != "replication" or backing.get("mode") != "secondary":
            raise ReleaseError(f"replica disk {target} is not committed by COLO")
        layer = backing["file"]
        location = layer["file"]
        rbd = ALLOWED_RBD.fullmatch(path)
        if rbd:
            matches = location.get("driver") == "rbd" and (location.get("pool"), location.get("image")) == rbd.groups()
            fmt = "raw"
        else:
            matches = location.get("driver") == "file" and location.get("filename") == path
            fmt = layer.get("driver")
        size = node.get("image", {}).get("virtual-size")
        if not matches or fmt not in {"raw", "qcow2"} or not isinstance(size, int) or size <= 0:
            raise ReleaseError(f"unverified committed replica {target}")
        checked[target] = {"path": path, "format": fmt, "size": size}
    return checked, nvram


def boot_xml(original, running, standby, disks, nvram):
    boot = ET.fromstring(original)
    live = ET.fromstring(running)
    if boot.findtext("uuid") != live.findtext("uuid") or live.findtext("name") != standby:
        raise ReleaseError("standby boot definition identity differs from the running replica")
    boot.attrib.pop("id", None)
    boot.find("name").text = standby
    devices = boot.find("devices")
    if boot.find(QEMU_XML + "commandline") is not None or devices.find("hostdev") is not None:
        raise ReleaseError("custom QEMU arguments and host devices need a separate boot contract")
    names = set()
    for disk in devices.findall("disk"):
        if disk.get("device") != "disk":
            source = disk.find("source")
            if source is not None and disk.get("device") == "cdrom":
                disk.remove(source)
            continue
        target = disk.find("target").get("dev")
        volume = disks[target]
        names.add(target)
        rbd = ALLOWED_RBD.fullmatch(volume["path"])
        disk.set("type", "block" if rbd else "file")
        for tag in ("source", "auth", "backingStore", "readonly", "shareable"):
            element = disk.find(tag)
            if element is not None:
                disk.remove(element)
        disk.insert(1, ET.Element("source", {"dev" if rbd else "file": volume["path"]}))
        driver = disk.find("driver")
        driver.set("type", volume["format"])
        if volume["format"] != "qcow2":
            metadata_cache = driver.find("metadata_cache")
            if metadata_cache is not None:
                driver.remove(metadata_cache)
    if names != disks.keys():
        raise ReleaseError("the source boot definition does not cover every registered standby disk")

    interfaces = {node.find("mac").get("address"): node for node in live.findall("devices/interface")}
    for interface in devices.findall("interface"):
        current = interfaces.pop(interface.find("mac").get("address"))
        if interface.get("type") != current.get("type") or current.find("source") is None:
            raise ReleaseError("replica network interface does not match the workload ABI")
        previous = interface.find("source")
        if previous is not None:
            interface.remove(previous)
        interface.append(current.find("source"))
        for tag in ("target", "link"):
            element = interface.find(tag)
            if element is not None:
                interface.remove(element)
    if interfaces:
        raise ReleaseError("incomplete replica network interface mapping")

    os_node = boot.find("os")
    if os_node.find("nvram") is not None:
        current = live.find("os/nvram")
        loader = live.find("os/loader")
        path = Path(current.text or "")
        if (len(nvram) != 1 or path.parent != NVRAM or current.get("format") != "qcow2"
                or loader.get("secure") != "no"
                or nvram[0].get("image", {}).get("filename") != str(path)):
            raise ReleaseError("replica EFI Non Secure Boot NVRAM could not be verified")
        for tag, element in (("loader", loader), ("nvram", current)):
            os_node.remove(os_node.find(tag))
            os_node.append(element)
    elif nvram:
        raise ReleaseError("unexpected replica NVRAM for BIOS guest")

    normalize_graphics(boot)
    for channel in devices.findall("channel"):
        source = channel.find("source")
        if source is not None and channel.get("type") == "unix":
            source.attrib.pop("path", None)
    for label in boot.findall("seclabel"):
        if label.get("type") == "dynamic":
            boot.remove(label)
    return ET.tostring(boot, encoding="unicode")


def normalize_graphics(definition):
    for graphics in definition.findall("devices/graphics"):
        if graphics.get("type") != "vnc":
            continue
        # Match the regular standby's host-local console normalization.
        graphics.set("port", "-1")
        graphics.set("autoport", "yes")
        graphics.set("listen", "0.0.0.0")
        for listen in graphics.findall("listen"):
            if listen.get("type") == "address":
                listen.set("address", "0.0.0.0")


def validate_paths(disks):
    for disk in disks.values():
        path = Path(disk["path"])
        rbd = ALLOWED_RBD.fullmatch(str(path))
        if rbd and not path.is_block_device():
            command("rbd", "map", "/".join(rbd.groups()), timeout=60)
            command("udevadm", "settle")
        if (rbd and not path.is_block_device()) or (not rbd and not stat.S_ISREG(path.stat().st_mode)):
            raise ReleaseError(f"registered replica disk not accessible: {path}")


def write_boot(path, definition):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as stream:
        try:
            stream.write(definition)
            stream.flush()
            os.fsync(stream.fileno())
            os.replace(stream.name, path)
        finally:
            Path(stream.name).unlink(missing_ok=True)


def check_promoted_process(domain, receipt, proof_path):
    identity = process_identity(domain)
    recorded = receipt.get("secondary_process")
    if recorded is not None:
        if recorded != identity:
            raise ReleaseError("replica process differs from the promoted protection generation")
        return

    # Existing promotion receipts predate the explicit process identity. A later
    # process cannot belong to that promotion, even if it uses the same domain UUID.
    seconds_since_boot = float(Path("/proc/uptime").read_text().split()[0])
    elapsed = seconds_since_boot - int(identity["start"]) / os.sysconf("SC_CLK_TCK")
    if time.time() - elapsed > proof_path.stat().st_mtime:
        raise ReleaseError("replica process started after its legacy promotion receipt")


def start_cold(name, spec, directory):
    proof_path = directory / f"{canonical_uuid(spec['uuid'])}.json"
    trusted = read_record(proof_path)
    for key in ("source_vm", "secondary_vm", "generation", "operation_id"):
        if spec[key] != trusted.get(key):
            raise ReleaseError("cold request differs from the retained promotion receipt")
    if trusted["secondary_vm"] != name or trusted["fence"].get("state") != "vm_stopped_fenced":
        raise ReleaseError("cold recovery requires a confirmed VM-fenced replica")
    active = Domain("qemu:///system", name)
    boot = directory / f"{trusted['operation_id']}.cold.xml"
    marker = directory / f"{trusted['operation_id']}.cold.json"
    plan = volume_plan(spec["plan"])
    stage = read_record(marker)
    if stage and stage.get("generation") != trusted["generation"]:
        raise ReleaseError("cold recovery receipt changed")
    if stage.get("state") == "running":
        if not active.active() or active.uuid() != spec["uuid"]:
            raise ReleaseError("previous cold boot is no longer active")
        committed_volumes(active, plan, cold=True)
        return
    if active.active() and stage.get("state") == "starting":
        if active.uuid() != spec["uuid"]:
            raise ReleaseError("different VM owns the cold standby")
        committed_volumes(active, plan, cold=True)
    else:
        if active.active():
            if active.uuid() != spec["uuid"]:
                raise ReleaseError("different VM owns the promoted standby")
            check_promoted_process(active, trusted, proof_path)
            active.pause()
            try:
                disks, nvram = committed_volumes(active, plan)
                definition = boot_xml(spec["definition"], active.virsh("dumpxml", "--security-info", name),
                                      name, disks, nvram)
                validate_paths(disks)
                write_boot(boot, definition)
                active.virsh("domxml-to-native", "qemu-argv", boot)
                if nvram:
                    nvram_path = ET.fromstring(definition).findtext("os/nvram")
                    backup = boot.with_suffix(".nvram")
                    if not backup.exists():
                        command("qemu-img", "convert", "-U", "-f", "qcow2", "-O", "qcow2", nvram_path, backup)
                    backup.chmod(0o600)
                write_record(marker, {"state": "prepared", "generation": trusted["generation"], "disks": disks})
            except (ReleaseError, OSError, ValueError, KeyError, AttributeError, subprocess.TimeoutExpired):
                active.qmp("cont")
                raise
            active.virsh("destroy", name)
            if active.active():
                raise ReleaseError("unable to confirm old replica process termination")
        stage = read_record(marker)
        if stage.get("state") not in {"prepared", "starting"}:
            raise ReleaseError("no verified cold boot plan to resume")
        validate_paths(stage["disks"])
        definition = ET.parse(boot).getroot()
        normalize_graphics(definition)
        write_boot(boot, ET.tostring(definition, encoding="unicode"))
        nvram_path = definition.findtext("os/nvram")
        if nvram_path and not Path(nvram_path).exists():
            command("qemu-img", "convert", "-f", "qcow2", "-O", "qcow2", boot.with_suffix(".nvram"), nvram_path)
        write_record(marker, {**stage, "state": "starting"})
        active.virsh("create", boot)
        if active.uuid() != spec["uuid"]:
            raise ReleaseError("new replica identity differs from the promotion receipt")
        committed_volumes(active, plan, cold=True)
    write_record(marker, {"state": "running", "generation": trusted["generation"]})
    boot.unlink(missing_ok=True)
    boot.with_suffix(".nvram").unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("verify-source", "boot"))
    parser.add_argument("name")
    parser.add_argument("request", type=Path)
    parser.add_argument("directory", type=Path, nargs="?")
    args = parser.parse_args()
    try:
        metadata = args.request.lstat()
        if os.geteuid() != 0 or not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != 0 or metadata.st_mode & 0o077:
            raise ReleaseError("untrusted cold recovery request")
        if args.action == "verify-source":
            check_source(args.name, read_record(args.request))
        else:
            spec = read_record(args.request)
            with (args.directory / f"{canonical_uuid(spec['uuid'])}.cold.lock").open("a") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                start_cold(args.name, spec, args.directory)
            print(json.dumps({"result": "ok", "operation_id": spec["operation_id"], "mode": "cold"}))
    except (ReleaseError, OSError, ValueError, KeyError, AttributeError, TypeError, subprocess.TimeoutExpired) as error:
        logging.error("FT cold recovery: %s", error)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
