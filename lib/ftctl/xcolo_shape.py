# SPDX-License-Identifier: Apache-2.0
"""Read the guest ABI and disk writers used by a planned COLO generation."""

import hashlib
import json
import re
import uuid
from xml.etree import ElementTree as ET

from xcolo_release import ReleaseError


MEMORY_UNITS = {
    "bytes": 1, "b": 1,
    "kib": 1024, "k": 1024, "kb": 1000,
    "mib": 1024**2, "m": 1024**2, "mb": 1000**2,
    "gib": 1024**3, "g": 1024**3, "gb": 1000**3,
}


def memory_bytes(element):
    try:
        return int(element.text) * MEMORY_UNITS[element.get("unit", "KiB").lower()]
    except (AttributeError, KeyError, TypeError, ValueError) as error:
        raise ReleaseError("libvirt memory size is not available") from error


def xml_signature(element):
    if element is None:
        return None
    children = [xml_signature(child) for child in element]
    return (element.tag, tuple(sorted(element.attrib.items())), (element.text or "").strip(), tuple(sorted(children)))


def address(element):
    value = element.find("address")
    if value is None:
        return None
    return dict(sorted(value.attrib.items()))


def indexed_pci_devices(devices):
    result = {}
    for device in devices:
        device_id = device.get("qdev_id")
        if device_id:
            result[device_id] = (device.get("bus"), device.get("slot"), device.get("function"))
        if device.get("pci_bridge"):
            result.update(indexed_pci_devices(device["pci_bridge"].get("devices", [])))
    return result


def image_path(filename):
    if filename.startswith("json:"):
        options = json.loads(filename[5:]).get("file", {})
        if options.get("driver") == "rbd":
            filename = f"/dev/rbd/{options.get('pool')}/{options.get('image')}"
    elif filename.startswith("rbd:"):
        filename = "/dev/rbd/" + filename[4:].split(":", 1)[0]
    if filename.startswith("/dev/rbd/"):
        return re.sub(r"/+", "/", filename)
    return filename


def live_disks(domain, definition, paths=None):
    graph = domain.graph()
    writers = {}
    for item in domain.qmp("query-block"):
        inserted = item.get("inserted")
        device = item.get("qdev") or ""
        if not inserted or inserted.get("ro") or item.get("removable") or device.startswith("/machine/system.flash"):
            continue
        alias = device.rstrip("/").split("/")[-1]
        if not alias or alias in writers:
            raise ReleaseError("a live disk has an ambiguous frontend")
        writers[alias] = inserted
    disks = {}
    aliases = set()
    pci_devices = None
    for disk in definition.findall("devices/disk[@device='disk']"):
        target = disk.find("target")
        driver = disk.find("driver")
        if target is None or driver is None or not target.get("dev") or not target.get("bus"):
            raise ReleaseError("a guest disk has no stable device definition")
        name = target.get("dev")
        if name in disks:
            raise ReleaseError(f"{name}: disk target is duplicated")
        alias = disk.find("alias")
        device_address = address(disk)
        if alias is None or not alias.get("name") or device_address is None:
            raise ReleaseError(f"{name}: disk address is not available")
        # Libvirt identifies a frontend either by its alias or by its QOM path.
        alias_name = alias.get("name")
        if device_address and device_address.get("type") == "pci":
            if pci_devices is None:
                pci_devices = indexed_pci_devices([device for bus in domain.qmp("query-pci") for device in bus["devices"]])
            declared = tuple(int(device_address[key], 0) for key in ("bus", "slot", "function"))
            if pci_devices.get(alias_name) != declared:
                raise ReleaseError(f"{name}: guest PCI disk address is unconfirmed")
        inserted = writers.get(alias_name)
        if alias_name in aliases or not inserted or inserted.get("node-name") not in graph.roots:
            raise ReleaseError(f"{name}: writable guest disk root is unconfirmed")
        aliases.add(alias_name)
        image = inserted.get("image", {})
        if paths is not None:
            paths[name] = image_path(image.get("filename", ""))
        size = image.get("virtual-size")
        if not isinstance(size, int) or size <= 0:
            raise ReleaseError(f"{name}: guest disk size is unavailable")
        disks[name] = {"target": name, "bus": target.get("bus"), "address": device_address,
                       "format": driver.get("type"), "virtual_size": size}
    if not disks or aliases != writers.keys():
        raise ReleaseError("live QEMU writers and approved guest disks have different frontends")
    return disks


def cpu_model(domain, cpu):
    if cpu is None:
        raise ReleaseError("the defined guest CPU model is unavailable")
    configured_model = cpu.findtext("model")
    mode = cpu.get("mode")
    if mode in {"host-passthrough", "host-model"}:
        requested_model = configured_model or "host"
    else:
        requested_model = configured_model
    if not requested_model:
        raise ReleaseError("the defined guest CPU model is unavailable")
    features = {item.get("name"): item.get("policy") in {"require", "force"}
                for item in cpu.findall("feature") if item.get("policy") in {"require", "force", "disable", "forbid"}}
    model = domain.qmp("query-cpu-model-expansion", type="full", model={"name": requested_model, "props": features}).get("model")
    if not model or not isinstance(model.get("props"), dict):
        raise ReleaseError("QEMU did not report the effective guest CPU features")
    serialized = json.dumps(model, sort_keys=True, separators=(",", ":"))
    return {"model": model["name"], "features": hashlib.sha256(serialized.encode()).hexdigest()}


def guest_shape(domain, disk_definition=None, paths=None):
    definition = ET.fromstring(domain.virsh("dumpxml", domain.name))
    # COLO inserts disks with QMP. The live libvirt XML may omit those devices.
    expected_disks = ET.fromstring(disk_definition) if disk_definition is not None else definition
    virtual_cpu = definition.find("vcpu")
    if virtual_cpu is None:
        raise ReleaseError("libvirt vCPU configuration is unavailable")
    max_cpu = int(virtual_cpu.text)
    current_cpu = int(virtual_cpu.get("current", max_cpu))
    observed_cpu = len(domain.qmp("query-cpus-fast"))
    available_cpu = sum(slot.get("vcpus-count", 1) for slot in domain.qmp("query-hotpluggable-cpus"))
    if current_cpu != observed_cpu or max_cpu != available_cpu or current_cpu <= 0 or current_cpu > max_cpu:
        raise ReleaseError("active QEMU vCPUs do not match the domain definition")

    memory = memory_bytes(definition.find("memory"))
    current_memory = definition.find("currentMemory")
    current_ram = memory_bytes(current_memory) if current_memory is not None else memory
    memory_maximum = definition.find("maxMemory")
    max_ram = memory_bytes(memory_maximum) if memory_maximum is not None else memory
    memory_qmp = domain.qmp("query-memory-size-summary")
    allocated = memory_qmp["base-memory"] + memory_qmp.get("plugged-memory", 0)
    if not (0 < current_ram <= allocated <= max_ram):
        raise ReleaseError("active memory allocation exceeds the verified domain range")

    vm_type = definition.find("os/type")
    if vm_type is None or not vm_type.get("machine") or not vm_type.get("arch"):
        raise ReleaseError("guest machine type is unavailable")
    loader = definition.find("os/loader")
    nvram = definition.find("os/nvram")
    cpu = definition.find("cpu")
    # Host paths, volume owners and standby VM UUIDs are placement metadata.
    firmware = {"loader": dict(sorted(loader.attrib.items())) if loader is not None else None,
                "nvram_format": nvram.get("format") if nvram is not None else None}
    return {
        "vcpus": {"current": current_cpu, "maximum": max_cpu},
        "memory": {"configured": current_ram, "allocated": allocated, "maximum": max_ram},
        "machine": vm_type.get("machine"), "arch": vm_type.get("arch"), "firmware": firmware,
        "cpu": xml_signature(cpu), "cpu_model": cpu_model(domain, cpu), "disks": live_disks(domain, expected_disks, paths),
    }


def verify_guest_pair(primary, standby, disk_definition):
    source = guest_shape(primary, disk_definition)
    peer = guest_shape(standby, disk_definition)
    differences = sorted(key for key in source if source[key] != peer[key])
    if differences:
        raise ReleaseError("guest ABI differs between the original and standby: " + ", ".join(differences))
    return source


def expected_shape(request):
    """Validate the Cloud plan's volume identities, placement and requested guest dimensions."""
    shape = request.get("guest_shape")
    if not isinstance(shape, dict):
        raise ReleaseError("a planned hardware change requires an expected guest shape")
    for group, names in (("vcpus", ("current", "maximum")),
                         ("memory", ("configured", "allocated", "maximum"))):
        values = shape.get(group)
        if not isinstance(values, dict) or set(values) != set(names):
            raise ReleaseError(f"invalid planned {group} dimensions")
        ordered = [values[name] for name in names]
        if any(type(value) is not int or value <= 0 for value in ordered) or ordered != sorted(ordered):
            raise ReleaseError(f"invalid planned {group} dimensions")
    volumes = shape.get("disks")
    if not isinstance(volumes, dict) or not volumes:
        raise ReleaseError("a planned hardware change requires at least one guest disk")
    identities = set()
    physical_paths = set()
    for target, volume in volumes.items():
        try:
            volume_uuid = str(uuid.UUID(volume["volume_uuid"]))
            peer_volume_uuid = str(uuid.UUID(volume["standby_volume_uuid"]))
            source_path, replica_path = volume["source_path"], volume["standby_path"]
            disk = volume["guest"]
            valid = (re.fullmatch(r"[a-zA-Z0-9_-]{1,10}", target) and disk["target"] == target
                     and all(isinstance(v, str) and v.startswith("/") for v in (source_path, replica_path))
                     and source_path != replica_path and volume_uuid != peer_volume_uuid
                     and disk["format"] in {"raw", "qcow2"} and type(disk["virtual_size"]) is int
                     and disk["virtual_size"] > 0 and isinstance(disk["bus"], str)
                     and isinstance(disk["address"], dict) and disk["address"].get("type")
                     and volume.get("standby_format", disk["format"]) in {"raw", "qcow2"})
        except (KeyError, ValueError, TypeError, AttributeError):
            valid = False
        if not valid:
            raise ReleaseError(f"{target}: invalid planned volume, backend or guest address")
        uuid_values = {volume_uuid, peer_volume_uuid}
        host_paths = {source_path, replica_path}
        if identities & uuid_values or physical_paths & host_paths:
            raise ReleaseError(f"{target}: a volume or physical path is reused")
        identities.update(uuid_values)
        physical_paths.update(host_paths)
    return shape


def verify_requested_guest(observed, requested):
    for key in ("vcpus", "memory"):
        if observed[key] != requested[key]:
            raise ReleaseError(f"actual {key} differ from the approved shape")
    if observed["disks"].keys() != requested["disks"].keys():
        raise ReleaseError("the actual disk targets differ from the approved shape")
    for target, expected in requested["disks"].items():
        if observed["disks"][target] != expected["guest"]:
            raise ReleaseError(f"{target}: guest disk size, format or address differs from the approved shape")


def verify_requested_shape(observed, requested, disk_layouts):
    verify_requested_guest(observed, requested)
    if disk_layouts.keys() != requested["disks"].keys():
        raise ReleaseError("the protected disk map differs from the approved shape")
    for target, expected in requested["disks"].items():
        if disk_layouts[target] != (expected["source_path"], expected["standby_path"]):
            raise ReleaseError(f"{target}: protected disk storage paths differ from the approved shape")


def merged_disk_definition(current, released, requested):
    live = ET.fromstring(current)
    devices = live.find("devices")
    if devices is None:
        raise ReleaseError("libvirt device definition is missing")
    current_targets = {disk.find("target").get("dev")
                       for disk in devices.findall("disk[@device='disk']") if disk.find("target") is not None}
    for disk in ET.fromstring(released).findall("devices/disk[@device='disk']"):
        target = disk.find("target").get("dev")
        if target in requested["disks"] and target not in current_targets:
            devices.append(disk)
    return ET.tostring(live, encoding="unicode")


def verify_requested_primary(primary, old_definition, requested):
    new_definition = merged_disk_definition(primary.virsh("dumpxml", primary.name), old_definition, requested)
    paths = {}
    observed = guest_shape(primary, new_definition, paths)
    verify_requested_guest(observed, requested)
    for target, expected in requested["disks"].items():
        if image_path(paths[target]) != image_path(expected["source_path"]):
            raise ReleaseError(f"{target}: active source device points to an unexpected volume")
    return observed
