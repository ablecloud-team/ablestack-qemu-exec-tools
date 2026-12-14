#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Observations only. Never modify tracing, issue QMP requests or authorize an action.
hangctl__diagnostic_run() {
  timeout -k 1 1 python3 -I -S - "$@"
}

hangctl_record_diagnostic() {
  local vm="$1" identity="$2" state="$3" latency="$4" incident="${5-}"
  local persist='' detail='' rc=0 result=ok
  local activity="${HANGCTL_ACTIVITY_DETAIL-}" guest="${HANGCTL_GUEST_DETAIL-}"
  HANGCTL_DIAGNOSTIC_DETAIL='diag_status=invalid_target'
  [[ "$vm" =~ ^[[:alnum:]_.:-]{1,128}$ && -n "${HANGCTL_STATE_DIR:-}" ]] || return 0
  if [[ "${HANGCTL_DRY_RUN:-1}" == 0 && "${HANGCTL_EVIDENCE_ENABLE:-0}" == 1 ]]; then
    persist="${HANGCTL_EVIDENCE_DIR:-}"
  fi
  detail="$(hangctl__diagnostic_run "$vm" "$identity" "$state" "$latency" "$incident" \
    "$HANGCTL_STATE_DIR" "$persist" "${HANGCTL_QMP_START_MS-}" "${HANGCTL_QMP_END_MS-}" \
    "${HANGCTL_QMP_RC-}" "${HANGCTL_OPERATION_STATE-}" \
    "${activity:0:2048}" "${guest:0:2048}" \
    2>/dev/null <<'PY'
import json
import os
import re
import sys
import time
from collections import Counter
from pathlib import Path

ROOT = Path("/")
PROC = ROOT / "proc"
MAX_BYTES = 128 * 1024
CLOCK = time.monotonic_ns
START = CLOCK()
RING = 24
HOST = {"thp_collapse_alloc", "thp_collapse_alloc_failed", "thp_fault_fallback",
        "compact_stall", "compact_fail", "numa_miss", "numa_pages_migrated",
        "pgscan_direct", "pgscan_kswapd", "pswpin", "pswpout"}
SIGNALS = {"activity_mono_ms", "net_rx_packets", "net_rx_bytes", "net_tx_dropped",
           "net_rx_dropped", "disk_await_ms", "disk_inflight", "disk_read_ops",
           "disk_write_ops", "disk_queue_ms", "disk_stalled", "host_dirty_kib",
           "host_writeback_kib", "main_run_ns", "main_wait_ns", "vcpu_run_ns",
           "vcpu_wait_ns", "io_run_ns", "io_wait_ns", "blocked_threads"}
missing = set()


def read(path, limit=4096):
    with path.open("rb") as f:
        raw = f.read(limit + 1)
    if len(raw) > limit:
        raise ValueError()
    return raw.decode().strip()


def number(text):
    return int(text) if re.fullmatch(r"[0-9]{1,20}", text) else None


def safe_word(text):
    return text if re.fullmatch("[A-Z0-9_]{1,48}", text) else "UNKNOWN"


def snapshot_host():
    counters = {}
    try:
        for line in read(PROC / "vmstat", 65536).splitlines():
            name, value = line.split()
            if name in HOST:
                counters[name] = int(value)
        if counters.keys() != HOST:
            missing.add("vmstat_partial")
    except (OSError, ValueError):
        missing.add("vmstat")
    try:
        for line in read(PROC / "pressure/memory").splitlines():
            kind, rest = line.split(" ", 1)
            if kind in ("some", "full"):
                counters["psi_memory_" + kind + "_us"] = int(rest.split("total=")[1])
    except (OSError, ValueError, IndexError):
        missing.add("memory_psi")
    return counters


def thread_summary(pid):
    # Record only state counts and bounded kernel wait symbols by role.
    # No free-form thread names, full stacks, argv, environment or smaps.
    counts = Counter()
    waits = Counter()

    def observe(task, role):
        state = read(task / "stat").rsplit(") ", 1)[1][0]
        if state not in "RSDTtIWXZ":
            raise ValueError()
        counts[role + "_" + state] += 1
        if state in ("D", "S"):
            wait = read(task / "wchan", 128)
            if not re.fullmatch(r"[a-zA-Z_][a-zA-Z0-9_.]{0,63}", wait):
                missing.add("wchan")
            else:
                waits[role + ":" + wait] += 1

    def tasks(directory, limit):
        with os.scandir(directory) as entries:
            for n, entry in enumerate(entries):
                if n >= limit or CLOCK() - START > 200_000_000:
                    missing.add("thread_budget")
                    break
                if entry.name.isdigit():
                    yield Path(entry.path)

    try:
        for task in tasks(PROC / pid / "task", 512):
            try:
                comm = read(task / "comm", 64)
                if task.name == pid:
                    observe(task, "main")
                elif re.fullmatch(r"CPU [0-9]+/KVM", comm):
                    observe(task, "vcpu")
                elif comm.startswith("IO iothread"):
                    observe(task, "io")
            except (OSError, ValueError, IndexError):
                missing.add("qemu_thread")
        for task in tasks(PROC, 4096):
            try:
                comm = read(task / "comm", 64)
                if comm == "vhost-" + pid:
                    observe(task, "vhost")
                elif comm == "khugepaged":
                    observe(task, "khugepaged")
            except (OSError, ValueError, IndexError):
                missing.add("host_thread")
    except OSError:
        missing.add("thread_directory")
    return {"states": counts, "waits": dict(waits.most_common(16))}


def save(path, obj):
    data = json.dumps(obj, separators=(",", ":")).encode()
    if len(data) > MAX_BYTES:
        raise ValueError()
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if path.parent.is_symlink() or path.is_symlink():
        raise ValueError()
    st = os.statvfs(path.parent)
    if st.f_bavail * st.f_frsize < 2 * MAX_BYTES:
        raise OSError(28, "space")
    # Admission already serializes samples for this VM. A fixed temporary
    # path bounds disk consumption even if the collection deadline expires.
    tmp = path.with_suffix(".new")
    tmp.unlink(missing_ok=True)
    try:
        fd = os.open(tmp, os.O_CREAT | os.O_WRONLY | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)


def record(vm, identity, state, latency, incident, directory, evidence, begin, end, rc, job, net, guest):
    uuid, pid, start = identity.split(":")
    boot = read(PROC / "sys/kernel/random/boot_id")
    if not all(re.fullmatch(r"[0-9a-f-]{36}", x) for x in (uuid, boot)):
        raise ValueError()
    if not number(pid) or not number(start) or not re.fullmatch(r"[A-Za-z0-9_-]{0,80}", incident):
        raise ValueError()
    state = safe_word(state)
    generation = [boot, identity]
    ring = Path(directory) / "diagnostics" / (vm + ".json")
    history = {}
    if ring.is_file() and not ring.is_symlink():
        try:
            history = json.loads(read(ring, MAX_BYTES))
            if history.get("generation") != generation:
                history = {}
        except (ValueError, AttributeError):
            missing.add("history")
            history = {}
    rows = history.get("samples", [])
    active = history.get("active", "")
    recovered = state in ("HEALTHY", "RECOVERED")
    failure = bool(incident) or number(rc) in (124, 137, 143) or state in ("SUSPECT", "HANG_CONFIRMED", "QMP_DEGRADED")
    first = not recovered and failure and (not active or (incident and incident != active))
    if first:
        active = incident or ("local-" + str(START))
    if state in ("RECOVERING", "ACTION_STARTED"):
        phase = "after_action"
    elif first or not active:
        phase = "first_delay" if first else "before_delay"
    elif recovered:
        phase = "recovered"
    else:
        phase = "after_action" if history.get("after_action") else "delayed"
    fields = {}
    for pair in (net + " " + guest).split():
        key, _, value = pair.partition("=")
        if key in SIGNALS and number(value) is not None:
            fields[key] = int(value)
    if "net_tx_dropped" not in fields:
        missing.add("tap")
    if "disk_inflight" not in fields:
        missing.add("disk")
    row = {"mono_ms": START // 1_000_000, "ts_ms": time.time_ns() // 1_000_000,
           "phase": phase, "state": state, "operation": safe_word(job),
           "qmp_start_ms": number(begin), "qmp_end_ms": number(end),
           "qmp_latency_ms": number(latency), "qmp_rc": number(rc),
           "signals": fields, "host": snapshot_host()}
    if first:
        row["threads"] = thread_summary(pid)
    if any(row[k] is None for k in ("qmp_start_ms", "qmp_end_ms", "qmp_rc")):
        missing.add("qmp")
    if read(PROC / pid / "stat").rsplit(") ", 1)[1].split()[19] != start:
        raise ValueError()
    if rows:
        row["gap_ms"] = row["mono_ms"] - rows[-1]["mono_ms"]
        if row["gap_ms"] > 90_000 or row["gap_ms"] < 0:
            missing.add("sample_gap")
    row["missing"] = sorted(missing)
    row["collect_ms"] = (CLOCK() - START) // 1_000_000
    # Retain the opening context independently of the rolling tail.
    opening = history.get("opening", [])
    if first:
        opening = [r for r in rows if r["phase"] == "before_delay"][-6:] + [row]
    rows = (rows + [row])[-RING:]
    if recovered and not active:
        opening = []
    total = (0 if first or not active else history.get("total", 0)) + int(bool(active))
    lost = max(0, total - RING - 1)
    current = {"generation": generation, "samples": rows, "opening": opening, "total": total,
               "active": "" if recovered else active, "after_action": phase == "after_action"}
    save(ring, current)
    if active and evidence and opening:
        # One latest incident per VM. Journal correlation uses the incident ID.
        save(Path(evidence) / "diagnostics" / (vm + ".json"),
             {"generation": generation, "incident_id": active, "tail_evicted": lost,
              "opening": opening, "samples": [r for r in rows if r["mono_ms"] > opening[-1]["mono_ms"]]})
    print("diag_status=" + ("partial" if missing else "ok"), "diag_phase=" + phase, "diag_evicted=" + str(lost),
          "diag_incident=" + (active or "none"), "diag_missing=" + (",".join(sorted(missing)) or "none"),
          "diag_ms=" + str((CLOCK() - START) // 1_000_000))


try:
    record(*sys.argv[1:])
except OSError as exc:
    print("diag_status=unavailable diag_errno=" + str(exc.errno or 0))
except (ValueError, TypeError, KeyError, IndexError):
    print("diag_status=invalid_sample")
PY
)" || rc=$?
  if [[ "$rc" != 0 || -z "$detail" ]]; then
    detail="diag_status=collector_failed diag_rc=$rc"
  fi
  HANGCTL_DIAGNOSTIC_DETAIL="$detail"
  [[ "$detail" == diag_status=ok* ]] || result=warn
  hangctl_log_event evidence diagnostic.sample "$result" "$vm" "$incident" "$rc" "$detail" || true
  return 0
}
