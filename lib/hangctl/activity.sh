#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Caller holds the VM operation lock.  Use the running libvirt status XML, not
# dumpxml/domstats: even a diagnostic libvirt request may queue behind QMP.
hangctl__activity_run() {
  timeout -k 1 4 python3 -I - "$@"
}

hangctl_sample_activity() {
  local vm="${1-}" identity="${2-}" cache result
  HANGCTL_NET_STATE=UNKNOWN
  HANGCTL_DISK_STATE=UNKNOWN
  HANGCTL_DISK_AUX=0
  HANGCTL_IO_STATE=UNKNOWN
  HANGCTL_POOL_ID=none
  HANGCTL_CLUSTER_ID=none
  HANGCTL_ACTIVITY_DETAIL="net_reason=sample_failed disk_reason=sample_failed"
  [[ "$vm" =~ ^[[:alnum:]_.:-]+$ && -n "${HANGCTL_STATE_DIR:-}" ]] || return 0
  cache="${HANGCTL_STATE_DIR}/${vm}.activity"
  if ! result="$(hangctl__activity_run "$vm" "$identity" "$cache" "${HANGCTL_SAMPLE_MAX_AGE_SEC:-90}" 2>/dev/null <<'PY'
import hashlib
import json
import os
import re
import stat
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path("/")
PROC = ROOT / "proc"
SYS = ROOT / "sys"
RUNTIME = ROOT / "run/libvirt/qemu"
NET = ("rx_packets", "rx_bytes", "tx_packets", "tx_bytes", "rx_dropped", "tx_dropped")
DISK = ("read_ops", "read_bytes", "write_ops", "write_bytes", "read_ms", "write_ms", "queue_ms")


def require(ok):
    if not ok:
        raise ValueError("invalid sample")


def read(path, limit=4096):
    with path.open("rb") as fp:
        raw = fp.read(limit + 1)
    require(0 < len(raw) <= limit)
    return raw.decode().strip()


def number(value):
    require(re.fullmatch(r"[0-9]{1,20}", value))
    result = int(value)
    require(result < 2**64)
    return result


def digest(*values):
    return hashlib.sha256(json.dumps(values).encode()).hexdigest()


def generation(vm, uuid, pid, start):
    require(read(RUNTIME / (vm + ".pid")) == pid)
    fields = read(PROC / pid / "stat").rsplit(") ", 1)[1].split()
    require(fields[19] == start)
    boot = read(PROC / "sys/kernel/random/boot_id")
    require(re.fullmatch(r"[a-f0-9-]{36}", boot))
    return [boot, uuid, pid, start]


def domain(vm, uuid, pid):
    xml = read(RUNTIME / (vm + ".xml"), 2**20)
    require("<!" not in xml.replace("<!--", ""))
    status = ET.fromstring(xml)
    require(status.tag == "domstatus" and status.get("pid") == pid)
    dom = status.find("domain")
    require(dom.findtext("uuid") == uuid and dom.findtext("name") == vm)
    devices = dom.find("devices")
    require(devices is not None and len(devices) <= 512)
    return devices


def net_devices(devices, pid):
    taps = {}
    for nic in devices.findall("interface"):
        if nic.get("type") not in ("bridge", "network", "ethernet"):
            raise NotImplementedError
        name = nic.find("target").get("dev")
        mac = nic.find("mac").get("address").lower()
        require(name not in taps and re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9_.-]{0,14}", name))
        require(re.fullmatch(r"(?:[0-9a-f]{2}:){5}[0-9a-f]{2}", mac))
        path = SYS / "class/net" / name
        index = number(read(path / "ifindex"))
        require(index > 0 and int(read(path / "tun_flags"), 0) & 2)
        bridge = os.path.basename(os.readlink(path / "master")) if (path / "master").is_symlink() else ""
        source = nic.find("source")
        if nic.get("type") == "bridge":
            require(bridge and source.get("bridge") == bridge)
        # A TAP's host MAC may differ from the guest MAC. Bind both identities.
        host_mac = read(path / "address")
        values = [number(read(path / "statistics" / k)) for k in NET]
        require(number(read(path / "ifindex")) == index)
        taps[name] = {"id": [index, mac, digest(bridge, host_mac)], "values": values}
    if taps:
        # Detect stale XML after TAP reuse, including across different VMs.
        owned = set()
        for fd in (PROC / pid / "fd").iterdir():
            try:
                if os.readlink(fd) == "/dev/net/tun":
                    info = read(PROC / pid / "fdinfo" / fd.name)
                    owned.update(re.findall(r"^iff:\s+(\S+)$", info, re.M))
            except FileNotFoundError:
                continue
        require(set(taps) <= owned)
    return taps


def devno(path):
    info = path.stat()
    require(stat.S_ISBLK(info.st_mode))
    return "%d:%d" % (os.major(info.st_rdev), os.minor(info.st_rdev))


def mapped_disk(path):
    require(path.startswith("/dev/") and ".." not in path.split("/"))
    device = ROOT / path[1:]
    name = device.resolve(strict=True).name
    if not re.fullmatch(r"rbd[0-9]+", name):
        raise NotImplementedError
    block = SYS / "class/block" / name
    number_pair = devno(device)
    require(read(block / "dev") == number_pair)
    seq = number(read(block / "diskseq"))
    meta = SYS / "bus/rbd/devices" / name[3:]
    pool = read(meta / "pool")
    image = read(meta / "name")
    image_id = read(meta / "image_id")
    require(pool and image and image_id)
    if path.startswith("/dev/rbd/"):
        require(path == "/dev/rbd/" + pool + "/" + image)
    # Pool names alone can collide across independent Ceph clusters.
    fsid_file = meta / "cluster_fsid"
    fsid = read(fsid_file) if fsid_file.exists() else ""
    pool_id = digest(fsid, pool)[:16] if fsid else "none"
    cluster_id = digest(fsid)[:16] if fsid else "none"
    fields = read(block / "stat").split()
    # Linux block/stat sectors are always in 512-byte units. In-flight is
    # a gauge, while read/write and weighted queue time are counters.
    values = [number(fields[0]), 512 * number(fields[2]),
              number(fields[4]), 512 * number(fields[6]),
              number(fields[3]), number(fields[7]), number(fields[10])]
    require(number(read(block / "diskseq")) == seq and devno(device) == number_pair)
    return {"id": [number_pair, seq, digest(path, fsid, pool, image, image_id)],
            "pool": pool_id, "cluster": cluster_id,
            "inflight": number(fields[8]), "values": values}


def disk_devices(devices, pid):
    disks = {}
    mapped = set()
    for disk in devices.findall("disk"):
        if disk.get("device") in ("cdrom", "floppy"):
            continue
        if disk.get("type") != "block" or disk.get("device") != "disk":
            raise NotImplementedError
        target = disk.find("target").get("dev")
        require(re.fullmatch(r"[a-zA-Z0-9_-]+", target) and target not in disks)
        cache = disk.find("driver").get("cache", "default")
        path = disk.find("source").get("dev")
        item = mapped_disk(path)
        pair = item["id"][0]
        require(pair not in mapped)
        mapped.add(pair)
        shared = disk.find("shareable") is not None or disk.find("readonly") is not None
        if any((SYS / "dev/block" / pair / "holders").iterdir()):
            shared = True
        serial = disk.findtext("serial", "")
        item["id"].append(digest(serial, cache, shared))
        item["shared"] = shared
        item["buffered"] = cache not in ("none", "directsync", "writethrough")
        item["writeback"] = cache == "writeback"
        disks[target] = item
    if not disks:
        return {}
    # A block device can be opened by multiple guests even without <shareable/>.
    owners = {entry["id"][0]: set() for entry in disks.values()}
    for pidfile in RUNTIME.glob("*.pid"):
        owner = read(pidfile)
        require(number(owner) > 0)
        for fd in (PROC / owner / "fd").iterdir():
            try:
                if not re.fullmatch(r"/dev/rbd[0-9]+", os.readlink(fd)):
                    continue
                pair = devno(fd)
                if pair in owners:
                    owners[pair].add(owner)
            except FileNotFoundError:
                continue
    mounts = {line.split()[2] for line in read(PROC / "self/mountinfo", 2**20).splitlines()}
    for item in disks.values():
        pair = item["id"][0]
        require(pid in owners[pair])
        if len(owners[pair]) != 1 or pair in mounts:
            item["shared"] = True
    return disks


def compare(rows, previous, keys, reset):
    if not rows:
        return "UNSUPPORTED", "no_device", {}, 0
    if reset or not previous:
        return "UNKNOWN", reset or "baseline", {}, 0
    if previous.keys() != rows.keys():
        return "UNKNOWN", "mapping_changed", {}, 0
    totals = dict.fromkeys(keys, 0)
    progress = auxiliary = shared = False
    if keys == DISK:
        totals.update(inflight=0, stalled=0, writeback=0)
    for name, row in rows.items():
        old = previous[name]
        if row["id"] != old["id"] or row.get("shared") != old.get("shared"):
            return "UNKNOWN", "mapping_changed", {}, 0
        require(len(old["values"]) == len(keys))
        delta = {}
        for key, cur, prev in zip(keys, row["values"], old["values"]):
            require(type(prev) is int and prev >= 0)
            if cur < prev:
                return "UNKNOWN", "counter_reset", {}, 0
            delta[key] = cur - prev
            totals[key] += delta[key]
        if keys == NET:
            if bool(delta["rx_packets"]) != bool(delta["rx_bytes"]):
                return "UNKNOWN", "partial_rx", {}, 0
            progress |= delta["rx_packets"] > 0
        elif row["shared"]:
            shared = True
            auxiliary |= bool(delta["read_ops"] or delta["write_ops"])
        else:
            for op in ("read", "write"):
                if bool(delta[op + "_ops"]) != bool(delta[op + "_bytes"]):
                    return "UNKNOWN", "partial_io", {}, 0
            # Per-device accounting keeps a busy root disk from hiding an
            # outstanding, non-completing queue on a separate data volume.
            totals["inflight"] += row["inflight"]
            totals["writeback"] += int(row["writeback"])
            if (old["inflight"] and row["inflight"] and
                    not delta["read_ops"] and not delta["write_ops"]):
                totals["stalled"] += 1
            progress |= delta["read_ops"] > 0
            if delta["write_ops"]:
                if row["buffered"]:
                    auxiliary = True
                else:
                    progress = True
    if keys == DISK:
        completions = totals["read_ops"] + totals["write_ops"]
        if completions:
            totals["await_ms"] = (totals["read_ms"] + totals["write_ms"]) // completions
    if progress:
        return "PROGRESS", "guest_rx" if keys == NET else "completed_io", totals, 0
    if shared:
        return "UNKNOWN", "shared", totals, int(auxiliary)
    if auxiliary:
        return "PROGRESS", "buffered_write", totals, 1
    return "NO_PROGRESS", "unchanged", totals, 0


def memory_detail():
    # These are host-wide diagnostics only. Never infer guest activity here.
    try:
        mem = read(PROC / "meminfo", 65536)
    except (OSError, ValueError):
        mem = ""
    for field in ("Dirty", "Writeback"):
        match = re.search(r"^" + field + r":\s+(\d+)\s+kB$", mem, re.M)
        yield "host_" + field.lower() + "_kib=" + (match[1] if match else "unknown")


def main(vm, identity, cache, max_age):
    cache = Path(cache)
    uuid, pid, start = identity.split(":")
    require(re.fullmatch(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}", uuid))
    require(number(pid) > 0 and number(start) > 0)
    gen = generation(vm, uuid, pid, start)
    devices = domain(vm, uuid, pid)
    now = time.monotonic_ns() // 1000000
    current = {"generation": gen, "ms": now}
    old = {}
    reset = "baseline"
    if cache.is_file() and not cache.is_symlink():
        old = json.loads(read(cache, 2**20))
        reset = "" if old["generation"] == gen else "generation_changed"
        if not reset and not 0 < now - old["ms"] <= number(max_age) * 1000:
            reset = "sample_gap"
    age = now - old["ms"] if not reset else 0
    detail = ["sample_ms=%d" % age, "activity_mono_ms=%d" % now]
    states = []
    for label, probe, keys in (("net", net_devices, NET), ("disk", disk_devices, DISK)):
        try:
            rows = probe(devices, pid)
            state, why, delta, aux = compare(rows, old.get(label), keys, reset)
            current[label] = rows
        except NotImplementedError:
            state, why, delta, aux = "UNSUPPORTED", "backend", {}, 0
        except (OSError, ValueError, TypeError, AttributeError, IndexError, KeyError, RuntimeError):
            state, why, delta, aux = "UNKNOWN", "mapping_or_read_error", {}, 0
        states.append(state)
        detail.append(label + "_reason=" + why)
        detail += [label + "_" + k + "=" + str(v) for k, v in delta.items()]
    require(gen == generation(vm, uuid, pid, start))
    disks = current.get("disk", {})
    pools = {(item["pool"], item["cluster"]) for item in disks.values()}
    pool, cluster = pools.pop() if len(pools) == 1 else ("none", "none")
    io = "UNKNOWN"
    if state in ("NO_PROGRESS", "PROGRESS") and not any(item["shared"] for item in disks.values()):
        io = "STALLED" if delta["stalled"] else "OK"
    detail += ["io_state=" + io, "pool_id=" + pool, *memory_detail()]
    # Never persist raw XML, command lines, device paths, or exception text.
    tmp = tempfile.NamedTemporaryFile(mode="w", dir=cache.parent, delete=False)
    try:
        with tmp:
            json.dump(current, tmp, separators=(",", ":"))
        os.replace(tmp.name, cache)
    finally:
        Path(tmp.name).unlink(missing_ok=True)
    print(*states, aux, io, pool, cluster, "disk_aux=" + str(aux), *detail)


main(*sys.argv[1:])
PY
)"; then
    rm -f -- "$cache" 2>/dev/null || true
    return 0
  fi
  # shellcheck disable=SC2034 # Output variables read by the policy caller.
  read -r HANGCTL_NET_STATE HANGCTL_DISK_STATE HANGCTL_DISK_AUX \
    HANGCTL_IO_STATE HANGCTL_POOL_ID HANGCTL_CLUSTER_ID HANGCTL_ACTIVITY_DETAIL <<< "$result"
}
