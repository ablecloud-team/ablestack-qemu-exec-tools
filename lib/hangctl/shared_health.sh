#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

# Called only after the operation/identity guards and the local activity
# sample. This function can veto an action, never authorize one.
hangctl_shared_health() {
  local vm="${1-}" identity="${2-}" failed="${3-}" result
  local PATH="${PATH:-/usr/bin:/bin}:/usr/local/bin"
  HANGCTL_SHARED_STATE=UNKNOWN
  HANGCTL_SHARED_DETAIL="shared_reason=observation_failed"
  [[ "$vm" =~ ^[[:alnum:]_.:-]+$ && -n "${HANGCTL_STATE_DIR:-}" ]] || return 0
  if ! result="$(timeout -k 1 5 python3 -I - "$identity" "$failed" "${HANGCTL_STATE_DIR}" \
      "${HANGCTL_IO_STATE:-UNKNOWN}" "${HANGCTL_POOL_ID:-none}" "${HANGCTL_CLUSTER_ID:-none}" \
      2>/dev/null <<'PY'
import fcntl
import hashlib
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

WINDOW_MS = 60000


def require(ok):
    if not ok:
        raise ValueError("untrusted observation")


def private_directory(path):
    require(path.is_absolute() and path.resolve(strict=True) == path)
    info = path.stat()
    require(info.st_uid == os.geteuid() and not info.st_mode & 0o022)


def load_events(file, boot):
    try:
        fd = os.open(file, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return {}
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid()
                and not info.st_mode & 0o077 and info.st_nlink == 1 and info.st_size <= 1048576)
        state = json.loads(stream.read(1048577))
    return state["events"] if state["boot"] == boot else {}


def same_process(entry):
    pid, start = entry["pid"], entry["ticks"]
    require(pid.isdigit() and start.isdigit())
    try:
        fields = Path("/proc", pid, "stat").read_text().rsplit(") ", 1)[1].split()
    except (FileNotFoundError, ProcessLookupError):
        return False
    return fields[19] == start and fields[0] not in ("Z", "X")


def observe(root, uid, pid, ticks, failed, io, pool):
    # Lock a dedicated directory, not the files replaced by atomic rename.
    private_directory(root)
    folder = root / "shared-health"
    folder.mkdir(mode=0o700, exist_ok=True)
    private_directory(folder)
    boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
    lock = os.open(folder, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX)
        now = time.monotonic_ns() // 1000000
        file = folder / "delays.json"
        old = load_events(file, boot)
        events = {key: value for key, value in old.items()
                  if key != uid and 0 <= now - value["ms"] <= WINDOW_MS and same_process(value)}
        # One entry per UUID, regardless of scan frequency or process restart.
        # A positive health check retires an earlier failure immediately.
        if failed or io == "STALLED":
            events[uid] = {"ms": now, "pid": pid, "ticks": ticks,
                           "qmp": failed, "pool": pool, "stalled": io == "STALLED"}
        if events != old:
            tmp = tempfile.NamedTemporaryFile(dir=folder, mode="w", delete=False)
            try:
                with tmp:
                    json.dump({"boot": boot, "events": events}, tmp, separators=(",", ":"))
                os.replace(tmp.name, file)
            finally:
                Path(tmp.name).unlink(missing_ok=True)
        host_count = sum(row["qmp"] for row in events.values())
        pool_count = sum(row["stalled"] and row["pool"] == pool
                         for row in events.values()) if pool != "none" else 0
        return host_count, pool_count
    finally:
        os.close(lock)


def cluster_health(cluster):
    # No repair commands. Do not inherit Ceph credentials or endpoint details
    # from a VM definition, or expose CLI output in the event stream.
    try:
        result = subprocess.run(["ceph", "status", "--format", "json"], timeout=2,
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, check=True)
        require(len(result.stdout) <= 1048576)
        data = json.loads(result.stdout)
        fsid = data["fsid"]
        require(isinstance(fsid, str) and fsid)
        actual = hashlib.sha256(json.dumps([fsid]).encode()).hexdigest()[:16]
        if actual != cluster:
            return "mismatch"
        health = data["health"]
        checks = health.get("checks", {})
        if health["status"] == "HEALTH_OK" and not checks:
            return "healthy"
        if health["status"] == "HEALTH_ERR" or any(
                key.startswith(("SLOW_OPS", "OSD_SLOW", "OSD_DOWN", "OSD_FULL",
                                "PG_AVAILABILITY", "PG_DEGRADED")) for key in checks):
            return "degraded"
        # A warning with no attributable cause cannot clear the guard.
        return "unknown"
    except subprocess.TimeoutExpired:
        return "timeout"
    except (OSError, subprocess.CalledProcessError, ValueError, TypeError, KeyError, AttributeError):
        return "unavailable"


def main(identity, qmp, state_dir, io, pool, cluster):
    uid, pid, ticks = identity.split(":")
    require(re.fullmatch(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}", uid))
    require(pid.isdigit() and ticks.isdigit() and qmp in ("0", "1"))
    require(io in ("OK", "STALLED", "UNKNOWN"))
    require(all(re.fullmatch(r"[a-f0-9]{16}|none", value) for value in (pool, cluster)))
    failed = qmp == "1"
    host_count, pool_count = observe(Path(state_dir), uid, pid, ticks, failed, io, pool)
    supported = pool != "none" and cluster != "none" and io != "UNKNOWN"
    ceph = "not_checked"
    if supported and (failed or io == "STALLED"):
        ceph = cluster_health(cluster)
    if pool_count >= 2 or ceph == "degraded":
        state, reason = "STORAGE_DEGRADED", "pool_stalls" if pool_count >= 2 else "ceph_health"
    elif host_count >= 2:
        state, reason = "HOST_DEGRADED", "multiple_qmp"
    elif io == "STALLED":
        state, reason = "IO_STALLED", "pending_without_completion"
    elif not supported:
        state, reason = "UNKNOWN", "storage_unverified"
    elif failed and ceph != "healthy":
        state, reason = "UNKNOWN", "ceph_unverified"
    else:
        state, reason = "OK", "no_common_delay"
    print(state, "shared_reason=" + reason, "host_delayed_vms=" + str(host_count),
          "pool_stalled_vms=" + str(pool_count), "ceph_probe=" + ceph)


main(*sys.argv[1:])
PY
)"; then
    return 0
  fi
  # shellcheck disable=SC2034 # Output variables read by the decision engine.
  read -r HANGCTL_SHARED_STATE HANGCTL_SHARED_DETAIL <<< "$result"
}
