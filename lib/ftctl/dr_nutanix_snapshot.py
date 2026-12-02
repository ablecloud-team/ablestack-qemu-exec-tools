#!/usr/bin/env python3
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements. See the NOTICE file
# distributed with this work for additional information.
"""Match FTCTL disk mappings to immutable Nutanix snapshot files."""

import json
import re
import sys

UUID = r"[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}"
LIVE_PATH = re.compile(rf"/(?P<container>[A-Za-z0-9_-]+)/[.]acropolis/vmdisk/(?P<disk>{UUID})")
SNAPSHOT_PATH = re.compile(
    rf"/(?P<container>[A-Za-z0-9_-]+)/[.]snapshot/(?:[A-Za-z0-9_.-]+/)+[.]acropolis/vmdisk/(?P<disk>{UUID})"
)


def snapshot_sources(mapping, vm, descriptor):
    disks = {}
    for entry in vm["vm_disk_info"]:
        if entry.get("is_cdrom"):
            continue
        address = entry["disk_address"]
        disk = address["vmdisk_uuid"]
        live = LIVE_PATH.fullmatch(address["ndfs_filepath"])
        size = entry["size"]
        if not live or live["disk"] != disk or disk in disks or type(size) is not int or size <= 0:
            raise ValueError("Prism inventory contains an invalid physical disk")
        disks[disk] = (live.group(0), size)
    mapped = mapping.get("disks", [])
    mapped_ids = {entry.get("sourcePath") for entry in mapped}
    devices = {entry.get("device") for entry in mapped}
    targets = {entry.get("targetPath") for entry in mapped}
    if not disks or mapped_ids != disks.keys() or len(disks) != len(mapped):
        raise ValueError("Prism disk set differs from the planned disk set")
    if len(devices) != len(mapped) or len(targets) != len(mapped):
        raise ValueError("Target disk mapping is ambiguous")
    paths = {}
    for entry in descriptor["status"]["snapshot_file_list"]:
        live = LIVE_PATH.fullmatch(entry.get("file_path", ""))
        if not live or live["disk"] not in disks:
            continue
        disk = live["disk"]
        path = entry.get("snapshot_file_path", "")
        match = SNAPSHOT_PATH.fullmatch(path)
        if (not match or match["disk"] != disk or match["container"] != live["container"]
                or live.group(0) != disks[disk][0] or disk in paths or "/../" in path or "/./" in path):
            raise ValueError("Prism snapshot disk path is invalid or ambiguous")
        paths[disk] = path
    if paths.keys() != disks.keys():
        raise ValueError("Prism snapshot does not cover the planned disk set")
    result = []
    for entry in mapped:
        disk = entry["sourcePath"]
        _, size = disks[disk]
        if entry.get("sizeBytes") != size or not entry.get("device") or not entry.get("targetPath"):
            raise ValueError("Target mapping differs from the Prism disk geometry")
        if (entry.get("targetType"), entry.get("targetFormat")) not in {("rbd", "raw"), ("file", "qcow2")}:
            raise ValueError("Unsupported Nutanix DR storage format")
        result.append({"source": paths[disk], "size": size, "mapping": entry})
    return result


if __name__ == "__main__":
    try:
        data = []
        for name in sys.argv[1:]:
            with open(name, encoding="utf-8") as handle:
                data.append(json.load(handle))
        print(json.dumps(snapshot_sources(*data)))
    except (KeyError, TypeError, ValueError, OSError) as error:
        print(f"DR_NUTANIX_DISK_MAPPING_INVALID: {type(error).__name__}", file=sys.stderr)
        sys.exit(132)
