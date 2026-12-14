#!/usr/bin/env bash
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

# Retain the original JSONL envelope. v2 adds a delivery ID, source boot and
# ordering data, and the VM/policy context of the current observation.
hangctl_log_rotate_if_needed() {
  local file="$HANGCTL_EVENTS_LOG" size limit="$HANGCTL_LOG_MAX_SIZE_MB"
  local count="$HANGCTL_LOG_ROTATE_COUNT" i
  [[ -f "$file" ]] || return 0
  size="$(stat -c %s -- "$file")" || return 1
  (( size >= limit * 1024 * 1024 )) || return 0
  hangctl_log_event logging log.rotate ok '' '' '' "reason=size_limit size_kb=$((size / 1024))" || return 1
  for ((i=count-1; i>=1; i--)); do
    if [[ -f "$file.$i" ]]; then
      mv -f -- "$file.$i" "$file.$((i+1))" || return 1
    fi
  done
  mv -f -- "$file" "$file.1" || return 1
  (umask 027; : > "$file")
}

hangctl_new_scan_id() {
  printf '%s-%s\n' "$(date +"%Y%m%d-%H%M%S")" "$(hangctl_rand_id)"
}

HANGCTL_SCAN_ID=""
HANGCTL_EVENT_SEQ=0

hangctl_set_scan_id() {
  HANGCTL_SCAN_ID="${1-}"
}

hangctl_get_scan_id() {
  echo "$HANGCTL_SCAN_ID"
}

hangctl__json_string() {
  local text="${1//\\/\\\\}"
  text="${text//\"/\\\"}"
  text="${text//$'\n'/\\n}"
  text="${text//$'\r'/\\r}"
  text="${text//$'\t'/\\t}"
  REPLY="\"${text//[[:cntrl:]]/?}\""
}

hangctl__format_event() {
  local stage="$1" event="$2" result="$3" vm="${4-}" incident="${5-}"
  local rc="${6-}" kvs="${7-}" REPLY ts boot uptime seconds fraction event_id seq
  local identity='' observation='' policy='' mode='' json details='' k v token
  local -a fields=()
  local -A used=()
  [[ -n "${HANGCTL_SCAN_ID:-}" ]] || HANGCTL_SCAN_ID="$(hangctl_new_scan_id)"
  HANGCTL_EVENT_SEQ=$((HANGCTL_EVENT_SEQ + 1))
  seq=$HANGCTL_EVENT_SEQ
  read -r boot < /proc/sys/kernel/random/boot_id || boot=unknown
  read -r event_id < /proc/sys/kernel/random/uuid || event_id="$boot-$BASHPID-$seq"
  read -r uptime _ < /proc/uptime || uptime=0.00
  seconds="${uptime%%.*}"
  fraction="${uptime#*.}000"
  ts="$(date '+%Y-%m-%dT%H:%M:%S.%N%:z')"
  if [[ -n "$vm" && "$vm" == "${HANGCTL_OBSERVATION_VM:-}" ]]; then
    identity="${HANGCTL_IDENTITY:-}"
    observation="${HANGCTL_OBSERVATION_STATE:-}"
    policy="${HANGCTL_POLICY_VERSION:-}"
    mode="${HANGCTL_EFFECTIVE_MODE:-}"
    incident="${incident:-${HANGCTL_INCIDENT_ID:-}}"
  fi

  # Split without pathname expansion. Drop unstructured payloads at source
  # (virsh stderr, command lines, file paths, XML and credentials).
  IFS=' ' read -r -a fields <<< "${kvs:0:16384}"
  for token in "${fields[@]}"; do
    [[ "$token" == *=* ]] || continue
    k="${token%%=*}"
    v="${token#*=}"
    [[ "$k" =~ ^[A-Za-z_][A-Za-z0-9_]{0,63}$ ]] || continue
    [[ -z "${used[$k]-}" ]] || continue
    used[$k]=1
    case "${k,,}" in
      *password*|*passwd*|*secret*|*credential*|*token*|*key*|*cookie*|*authorization*|*auth*|*xml*|*argv*|*command*|*raw*|*stderr*|*stdout*|*err*|*message*|*payload*|*environ*|*path*|*url*|*stack*|config|detail|server|mount*|include_re*|exclude_re*)
        v=redacted ;;
      *)
        if [[ ! "$v" =~ ^[a-zA-Z0-9_.,:%+@/-]{0,256}$ || "$v" == *://* || "$v" == *@* ]]; then
          v=redacted
        fi ;;
    esac
    [[ "$k" != identity || "$v" == redacted ]] || identity="$v"
    [[ "$k" != final || "$v" == redacted ]] || observation="$v"
    [[ "$k" != policy_version || "$v" == redacted ]] || policy="$v"
    details+="${details:+,}\"$k\":\"$v\""
  done

  json="{\"schema_version\":2,\"event_id\":\"$event_id\",\"seq\":$seq"
  json+=",\"ts\":\"$ts\",\"boot_id\":\"$boot\",\"boottime_ms\":$((10#$seconds * 1000 + 10#${fraction:0:3}))"
  hangctl__json_string "$HANGCTL_SCAN_ID"
  json+=",\"scan_id\":$REPLY"
  if [[ -n "$vm" ]]; then
    hangctl__json_string "$vm"
    json+=",\"vm\":$REPLY"
  fi
  if [[ "$incident" =~ ^[A-Za-z0-9_.:-]{1,128}$ ]]; then
    json+=",\"incident_id\":\"$incident\""
  fi
  if [[ "$identity" =~ ^([0-9a-fA-F-]{36}):([0-9]+):([0-9]+)$ ]]; then
    json+=",\"vm_uuid\":\"${BASH_REMATCH[1]}\",\"generation\":\"$identity\""
  fi
  if [[ "$observation" =~ ^[a-zA-Z_]{1,64}$ ]]; then
    json+=",\"state\":\"$observation\""
  fi
  [[ "$policy" =~ ^[a-zA-Z0-9_.:-]{1,96}$ ]] || policy=unknown
  [[ "$mode" =~ ^[a-zA-Z_-]{1,48}$ ]] || mode=unknown
  json+=",\"policy_version\":\"$policy\",\"mode\":\"$mode\""
  local dry="${HANGCTL_DRY_RUN:-unknown}"
  [[ "$dry" == 0 || "$dry" == 1 ]] || dry=unknown
  json+=",\"dry_run\":\"$dry\""
  if [[ "${kvs}" =~ (^|[[:space:]])qmp_ms=([0-9]{1,10})($|[[:space:]]) ]]; then
    json+=",\"elapsed_ms\":$((10#${BASH_REMATCH[2]}))"
  fi
  for k in stage event result; do
    hangctl__json_string "${!k}"
    json+=",\"$k\":$REPLY"
  done
  [[ ! "$rc" =~ ^(0|[1-9][0-9]{0,8})$ ]] || json+=",\"rc\":$rc"
  [[ -z "$details" ]] || json+=",\"details\":{$details}"
  HANGCTL_EVENT_JSON="$json}"
}

hangctl_log_event() {
  local path="${HANGCTL_EVENTS_LOG:-/var/log/ablestack-vm-hangctl/events.log}"
  local parent="${path%/*}"
  [[ "$parent" != "$path" ]] || parent=.
  [[ -d "$parent" ]] || mkdir -p -- "$parent" || return 1
  hangctl__format_event "$@" || return 1
  if [[ ! -e "$path" ]]; then
    (umask 027; : >> "$path") || return 1
  fi
  printf '%s\n' "$HANGCTL_EVENT_JSON" >> "$path"
}

hangctl_log_event_console() {
  hangctl__format_event "$@" || return 1
  printf '%s\n' "$HANGCTL_EVENT_JSON"
}

# Reduce rotated logs without re-executing any probes or importing policy.
# Keep the latest observation and action separately; a stop is not recovery.
hangctl_replay_events() {
  (( $# > 0 )) || { echo 'replay requires at least one JSONL file' >&2; return 2; }
  python3 -I -S - "$@" <<'PY'
import datetime
import hashlib
import json
import re
import sys

KINDS = {
    "vm.decision": "decision", "vm.operation_guard": "guard",
    "incident.start": "attempt", "action.gate": "gate",
    "action.destroy": "command", "action.kill.term": "command",
    "action.kill.k9": "command", "verify.domstate": "verification",
    "incident.end": "outcome", "vm.recovery": "recovery",
}
SAFE = set("""previous final state verdict reason result note phase dry_run
planned_action policy_version mode qmp_rc qmp_ms failures qmp_age stopped_age
window confirmations qga cpu net_state disk_state shared worker sample_ms
activity_mono_ms disk_aux net_rx_packets net_rx_bytes net_tx_dropped
disk_read_ops disk_write_ops disk_await_ms disk_inflight guest_reason cpu_reason
net_reason disk_reason qga_reason worker_reason shared_reason io_state
service_recovery confirm_window duration_sec status decision domstate
attention_required stuck_sec elapsed_ms diagnostic_id diag_incident""".split())


def clean(value):
    if isinstance(value, (str, int)) and re.fullmatch(r"[A-Za-z0-9_.:,%+-]{1,160}", str(value)):
        return value
    return "unknown"


def order(record):
    stamp = record["ts"]
    converted = re.sub(r"(\.\d{6})\d+", r"\1", stamp).replace("Z", "+00:00")
    wall = datetime.datetime.fromisoformat(converted).timestamp()
    return (wall, record.get("seq", 0), record["event_id"])


def newer(new, old):
    if (old.get("boot_id") and old.get("boot_id") == new.get("boot_id") and
            type(old.get("boottime_ms")) is int and type(new.get("boottime_ms")) is int and
            old["boottime_ms"] != new["boottime_ms"]):
        return new["boottime_ms"] > old["boottime_ms"]
    return order(new) > order(old)


def consume(raw):
    rec = json.loads(raw)
    if not isinstance(rec, dict) or not rec.get("vm") or rec.get("event") not in KINDS:
        return
    version = rec.get("schema_version", 1)
    if version not in (1, 2):
        raise ValueError()
    meta = rec.get("details", {})
    details = {k: clean(v) for k, v in meta.items() if k in SAFE}
    selected = {k: clean(rec[k]) for k in (
        "event", "stage", "result", "ts", "scan_id", "event_id", "boot_id",
        "generation", "vm_uuid", "policy_version", "mode", "state", "rc",
        "elapsed_ms", "boottime_ms", "seq") if k in rec}
    selected["schema_version"] = version
    selected["details"] = details
    selected.setdefault("event_id", hashlib.sha256(raw.strip()).hexdigest())
    order(selected)
    vm = clean(rec["vm"])
    incident = clean(rec.get("incident_id", "unassigned"))
    simulation = str(rec.get("dry_run", details.get("dry_run", "0"))) == "1"
    key = (vm, incident, simulation)
    group = latest.setdefault(key, {})
    kind = KINDS[selected["event"]]
    if kind not in group or newer(selected, group[kind]):
        group[kind] = selected


latest = {}
bad = 0
for filename in sys.argv[1:]:
    try:
        with open(filename, "rb") as stream:
            for raw in stream:
                try:
                    if len(raw) > 65536:
                        raise ValueError()
                    consume(raw)
                except (ValueError, AttributeError, TypeError, KeyError, OverflowError, RecursionError):
                    bad += 1
    except OSError:
        sys.exit("replay: input unavailable")

for (vm, incident, simulation), group in sorted(latest.items()):
    decision = group.get("decision", {})
    state = decision.get("details", {}).get("final", decision.get("state", "UNKNOWN"))
    outcome = group.get("outcome", {}).get("details", {}).get("result", "none")
    verify = group.get("verification", {})
    confirmed = (not simulation and verify.get("result") == "ok" and
                 verify.get("details", {}).get("result") == "stopped")
    recovery = not simulation and state == "RECOVERED"
    print(json.dumps({"schema_version": 2, "vm": vm, "incident_id": incident,
                      "dry_run": simulation, "state": state, "action_result": outcome,
                      "stop_verified": confirmed, "recovery_verified": recovery,
                      "observations": group}, sort_keys=True, separators=(",", ":")))
if bad:
    print("replay: skipped %d invalid records" % bad, file=sys.stderr)
PY
}
