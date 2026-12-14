#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

# Only the literal guest-ping success response is a positive heartbeat. Keep
# transport errors and policy denials separate, never log arbitrary agent text.
hangctl__guest_ping() {
  local vm="$1" ping_out='' ping_err='' ping_rc=0
  LC_ALL=C hangctl_virsh "${HANGCTL_QGA_TIMEOUT_SEC:-5}" ping_out ping_err ping_rc -- \
    -c qemu:///system qemu-agent-command "$vm" '{"execute":"guest-ping"}' || true
  HANGCTL_QGA_STATE=ERROR
  case "$ping_rc" in
    124|137|143) HANGCTL_QGA_STATE=TIMEOUT; return 0 ;;
    0)
      if [[ "${ping_out//[[:space:]]/}" == '{"return":{}}' ]]; then
        HANGCTL_QGA_STATE=ALIVE
        return 0
      fi ;;
  esac
  case "${ping_err,,} ${ping_out,,}" in
    *'permission denied'*|*'not authorized'*|*'not allowed'*|*'commandnotfound'*|\
    *'has been disabled'*|*'is disabled'*|*'not permitted'*|*'blocked by'*)
      HANGCTL_QGA_STATE=DENIED ;;
    *'guest agent is not configured'*|*'guest agent channel is not configured'*|\
    *'guest agent is not connected'*|*'guest agent is not installed'*)
      HANGCTL_QGA_STATE=ABSENT ;;
    *'timed out'*|*'timeout expired'*) HANGCTL_QGA_STATE=TIMEOUT ;;
  esac
}

hangctl__guest_run() {
  timeout -k 1 3 python3 -I - "$@"
}

hangctl_sample_guest() {
  local vm="${1-}" identity="${2-}" enabled="${3:-1}" cache result intermediate=0
  HANGCTL_QGA_STATE=SKIPPED
  HANGCTL_CPU_STATE=UNKNOWN
  HANGCTL_GUEST_DETAIL="cpu_reason=sample_failed"
  [[ "$vm" =~ ^[[:alnum:]_.:-]+$ && -n "${HANGCTL_STATE_DIR:-}" ]] || return 0
  cache="${HANGCTL_STATE_DIR}/${vm}.guest"
  if [[ "$enabled" == 1 && -n "$identity" ]]; then
    hangctl__guest_ping "$vm"
  elif [[ "$enabled" == 0 && "${FUNCNAME[1]-}" == hangctl_focus_activity_locked &&
          -n "$identity" && "${HANGCTL_FOCUS_IDENTITY:-}" == "$identity" ]]; then
    intermediate=1
  fi
  if ! result="$(hangctl__guest_snapshot "$vm" "$identity" "$cache" "${HANGCTL_SAMPLE_MAX_AGE_SEC:-90}" \
      "$HANGCTL_QGA_STATE" "$intermediate" "${HANGCTL_POLICY_VERSION:-}" sample)"; then
    rm -f -- "$cache" 2>/dev/null || true
    return 0
  fi
  # shellcheck disable=SC2034 # Output variables read by the policy caller.
  read -r HANGCTL_CPU_STATE HANGCTL_GUEST_DETAIL <<< "$result"
}

# After any slow API/health checks, use only local evidence to veto a resumed
# execution. Every tracked TID must still be stopped with no new CPU time.
hangctl_guest_still_stopped() {
  local vm="$1" identity="$2"
  [[ "$vm" =~ ^[[:alnum:]_.:-]+$ && -n "${HANGCTL_STATE_DIR:-}" && -n "${HANGCTL_POLICY_VERSION:-}" ]] || return 1
  hangctl__guest_snapshot "$vm" "$identity" "$HANGCTL_STATE_DIR/$vm.guest" \
    "${HANGCTL_SAMPLE_MAX_AGE_SEC:-90}" SKIPPED 0 "$HANGCTL_POLICY_VERSION" veto
}

hangctl__guest_snapshot() {
  hangctl__guest_run "$@" 2>/dev/null <<'PY'
import json
import os
import re
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path("/")


def require(ok):
    if not ok:
        raise ValueError("unverified thread sample")


def read(path, limit=4096):
    with path.open("rb") as f:
        data = f.read(limit + 1)
    require(0 < len(data) <= limit)
    return data.decode().strip()


def thread_stats(task):
    fields = read(task / "stat").rsplit(") ", 1)[1].split()
    runtime, wait, switches = map(int, read(task / "schedstat").split())
    require(min(runtime, wait, switches) >= 0)
    require(fields[0] in ("S", "R", "T", "D", "t", "I"))
    return [fields[19], fields[0], runtime, wait]


def snapshot(proc, pid, start, dom):
    # The kernel can reuse TIDs. Keep each logical CPU, TID and start tick.
    expected_cpu = dom.find("vcpu")
    count = int(expected_cpu.get("current", expected_cpu.text))
    expected_io = int(dom.findtext("iothreads", "0"))
    require(0 < count <= 4096 and 0 <= expected_io <= 4096)
    rows = {}
    taskdir = proc / "task"
    tids = os.listdir(taskdir)
    require(len(tids) <= 8192)
    for tid in tids:
        task = taskdir / tid
        name = read(task / "comm")
        if tid == pid:
            role = "main"
        elif re.fullmatch(r"CPU [0-9]+/KVM", name):
            role = "vcpu" + name.split()[1].split("/")[0]
        elif re.fullmatch(r"IO iothread[0-9]+", name):
            role = "io" + name[len("IO iothread"):]
        else:
            continue
        require(role not in rows)
        rows[role] = [tid] + thread_stats(task)
    require(rows["main"][1] == start)
    require(sum(key.startswith("vcpu") for key in rows) == count)
    require(sum(key.startswith("io") for key in rows) == expected_io)
    require(set(tids) == set(os.listdir(taskdir)))
    return rows


def classify(old, rows):
    if old.keys() != rows.keys() or any(row[:2] != old[k][:2] for k, row in rows.items()):
        return "UNKNOWN", "thread_change", {}
    totals = dict(vcpu_count=0, io_count=0, vcpu_ran=0, blocked_threads=0,
                  main_run_ns=0, main_wait_ns=0, vcpu_run_ns=0, vcpu_wait_ns=0,
                  io_run_ns=0, io_wait_ns=0)
    stopped = True
    for key, row in rows.items():
        previous = old[key]
        run, wait = row[3] - previous[3], row[4] - previous[4]
        if min(run, wait) < 0:
            return "UNKNOWN", "counter_reset", {}
        group = key.rstrip("0123456789")
        totals[group + "_run_ns"] += run
        totals[group + "_wait_ns"] += wait
        if group != "main":
            totals[group + "_count"] += 1
        if group == "vcpu" and run:
            totals["vcpu_ran"] += 1
        if row[2] in ("D", "t"):
            totals["blocked_threads"] += 1
        stopped &= previous[2] == row[2] == "T" and run == 0
    if stopped:
        return "STOPPED", "all_stopped", totals
    if totals["blocked_threads"]:
        return "UNKNOWN", "blocked_or_traced", totals
    if totals["vcpu_ran"]:
        return "PROGRESS", "vcpu_executed", totals
    if all(row[2] in ("S", "I") for row in rows.values()):
        return "IDLE", "sleeping", totals
    return "UNKNOWN", "inconclusive", totals


def main(vm, identity, filename, max_age, ping, intermediate, policy, mode):
    uuid, pid, start = identity.split(":")
    require(re.fullmatch(r"[a-f0-9-]{36}", uuid))
    require(re.fullmatch(r"[1-9][0-9]*", pid) and start.isdigit())
    proc = ROOT / "proc" / pid
    status = ROOT / "run/libvirt/qemu"
    pidfile = status / (vm + ".pid")
    require(read(pidfile) == pid)
    xml = read(status / (vm + ".xml"), 2**20)
    require("<!" not in xml.replace("<!--", ""))
    domain = ET.fromstring(xml)
    require(domain.tag == "domstatus" and domain.get("pid") == pid)
    dom = domain.find("domain")
    require(dom.findtext("uuid") == uuid and dom.findtext("name") == vm)
    boot = read(ROOT / "proc/sys/kernel/random/boot_id")
    require(re.fullmatch(r"[a-f0-9-]{36}", boot))
    gen = [boot, identity]
    cache = Path(filename)
    previous = {}
    if cache.is_file() and not cache.is_symlink():
        previous = json.loads(read(cache, 2**20))
    same = previous.get("generation") == gen
    now = time.monotonic_ns() // 1000000
    rows = snapshot(proc, pid, start, dom)
    require(read(pidfile) == pid and thread_stats(proc / "task" / pid)[0] == start)
    age = now - previous["ms"] if same else 0
    if mode == "veto":
        # This read cannot become a new confirmation or refresh the cache.
        require(same and previous.get("qga_policy") == policy and
                0 <= age <= int(max_age) * 1000)
        require(classify(previous["threads"], rows)[0] == "STOPPED")
        require(thread_stats(proc / "task" / pid) == rows["main"][1:])
        return
    if not same:
        state, reason, detail = "UNKNOWN", "baseline", {}
    elif not 0 < age <= int(max_age) * 1000:
        state, reason, detail = "UNKNOWN", "sample_gap", {}
    else:
        state, reason, detail = classify(previous["threads"], rows)
    # Only an ALIVE followed by uninterrupted real probes can qualify a
    # timeout. CPU-only focus ticks cannot refresh that independent clock.
    focus_only = intermediate == "1" and ping == "SKIPPED"
    if focus_only and not policy:
        policy = previous.get("qga_policy", "")
    last = previous.get("qga_ms")
    seen = (same and 0 < age <= int(max_age) * 1000 and
            previous.get("qga_seen") is True and previous.get("qga_policy") == policy and
            type(last) is int and 0 < last <= previous["ms"] and
            0 < now - last <= int(max_age) * 1000 and
            (focus_only or ping in ("ALIVE", "TIMEOUT")))
    qualified = ping == "ALIVE" or seen
    qga_ms = last if focus_only and seen else now if qualified else 0
    current = {"generation": gen, "ms": now, "threads": rows, "qga_seen": qualified,
               "qga_ms": qga_ms, "qga_policy": policy}
    tmp = tempfile.NamedTemporaryFile(mode="w", dir=cache.parent, delete=False)
    try:
        with tmp:
            json.dump(current, tmp, separators=(",", ":"))
        os.replace(tmp.name, cache)
    finally:
        Path(tmp.name).unlink(missing_ok=True)
    print(state, "cpu_reason=" + reason, "cpu_sample_ms=" + str(max(0, age)),
          "qga_seen=" + str(int(qualified)), "qga_prior=" + str(int(seen and not focus_only)),
          *(key + "=" + str(value) for key, value in detail.items()))


main(*sys.argv[1:])
PY
}
