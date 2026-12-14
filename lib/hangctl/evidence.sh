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

# Commit 09:
# - Evidence collection (text + journal) BEFORE any action
# - Memory dump generation (virsh dump --memory-only) with disk/rate checks
# - Write pointer files under evidence dir; keep dump files under HANGCTL_DUMP_DIR

# Scans run each VM in its own subshell. Reserve an attempt before launching
# virsh; a failed or timed-out dump also consumes the slot. Use one ledger,
# lock and temporary file regardless of the number of scans and workers.
hangctl__reserve_dump_slot() (
  local root="${HANGCTL_STATE_DIR:-${HANGCTL_RUN_DIR:-}}" max="${HANGCTL_DUMP_MAX_PER_SCAN:-1}"
  local scan now id stamp used count=0 active=0 ledger lock_fd
  umask 077
  scan="$(hangctl_get_scan_id)" || return 2
  [[ "$scan" =~ ^[a-zA-Z0-9._-]{1,96}$ && "$max" =~ ^[0-9]{1,6}$ && -n "$root" ]] || return 2
  [[ -d "$root" && ! -L "$root" ]] || return 2
  ledger="$root/.dump-slots"
  [[ ! -L "$ledger" && ! -L "$ledger.lock" && ! -L "$ledger.new" ]] || return 2
  exec {lock_fd}>>"$ledger.lock" || return 2
  flock -w 1 "$lock_fd" || return 2
  read -r now _ < /proc/uptime || return 2
  now="${now%%.*}"
  trap 'rm -f -- "$ledger.new"' EXIT
  : > "$ledger.new" || return 2
  if [[ -e "$ledger" ]]; then
    [[ -f "$ledger" && -r "$ledger" ]] || return 2
    while read -r id stamp used; do
      [[ "$id" =~ ^[a-zA-Z0-9._-]{1,96}$ && "$stamp" =~ ^[0-9]+$ && "$used" =~ ^[0-9]+$ ]] || return 2
      if [[ "$id" == "$scan" ]]; then
        count=$used
      elif (( stamp <= now && now - stamp < 86400 )); then
        active=$((active + 1))
        (( active < 1024 )) || return 2
        printf '%s %s %s\n' "$id" "$stamp" "$used" >> "$ledger.new" || return 2
      fi
    done < "$ledger"
  fi
  (( count < 10#$max )) || return 1
  printf '%s %s %s\n' "$scan" "$now" "$((count + 1))" >> "$ledger.new" || return 2
  mv -f -- "$ledger.new" "$ledger" || return 2
)

hangctl__sanitize_name() {
  local s="${1-}"
  s="${s//\//_}"
  s="${s// /_}"
  s="${s//:/_}"
  echo "${s}"
}

hangctl_evidence_dir() {
  # usage: hangctl_evidence_dir <vm> <incident_id>
  local vm="${1-}"
  local incident_id="${2-}"
  local scan_id
  scan_id="$(hangctl_get_scan_id)"
  [[ -z "${scan_id}" ]] && scan_id="$(hangctl_new_scan_id)"
  local base="${HANGCTL_EVIDENCE_DIR-}"
  [[ -z "${base}" ]] && base="/var/log/ablestack-vm-hangctl/evidence"
  local vmsafe
  vmsafe="$(hangctl__sanitize_name "${vm}")"
  echo "${base}/${scan_id}/${incident_id}/${vmsafe}"
}

hangctl_dump_dir_for_incident() {
  # usage: hangctl_dump_dir_for_incident <vm> <incident_id>
  local vm="${1-}"
  local incident_id="${2-}"
  local scan_id
  scan_id="$(hangctl_get_scan_id)"
  [[ -z "${scan_id}" ]] && scan_id="$(hangctl_new_scan_id)"
  local base="${HANGCTL_DUMP_DIR-}"
  [[ -z "${base}" ]] && base="/var/lib/libvirt/dump"
  local vmsafe
  vmsafe="$(hangctl__sanitize_name "${vm}")"
  echo "${base}/${vmsafe}/${scan_id}/${incident_id}"
}

hangctl__write_file() {
  local path="${1-}"
  local content="${2-}"
  local dir
  dir="$(dirname "${path}")"
  (umask 077
    mkdir -p "$dir" || exit 1
    [[ ! -L "$path" ]] || exit 1
    printf '%s\n' "$content" > "$path"
  )
}

# Keep raw journals, libvirt XML and diagnostics out of temporary files, too.
# Only fixed fields and known event categories cross the pipe.
hangctl__safe_evidence() {
  python3 -I -S -c '
import json
import re
import sys
import xml.etree.ElementTree as ET

kind = sys.argv[1]
raw = sys.stdin.buffer.read(1024 * 1024 + 1)
if len(raw) > 1024 * 1024:
    sys.exit(1)
text = raw.decode(errors="replace").strip()
uuid = r"[a-fA-F0-9]{8}-(?:[a-fA-F0-9]{4}-){3}[a-fA-F0-9]{12}"
if kind == "journal.libvirtd":
    categories = {
        "timeout": r"timed? out|timeout",
        "eof": "end of file",
        "domain_missing": "domain not found",
        "monitor": "monitor|qmp",
        "io_error": "input/output error",
        "busy": "resource busy",
    }
    for line in text.splitlines():
        row = json.loads(line)
        safe = {k: str(row[k]) for k in ("__REALTIME_TIMESTAMP", "__MONOTONIC_TIMESTAMP", "PRIORITY", "_PID")
                if re.fullmatch(r"[0-9]{1,20}", str(row.get(k, "")))}
        msg = str(row.get("MESSAGE", "")).lower()
        safe["category"] = next((k for k, regex in categories.items() if re.search(regex, msg)), "other")
        print(json.dumps(safe, separators=(",", ":")))
elif kind == "virsh.dumpxml":
    if "<!" in text.replace("<!--", ""):
        sys.exit(1)
    root = ET.fromstring(text)
    safe = ET.Element("domain")
    for key in ("uuid", "memory", "currentMemory", "vcpu", "iothreads"):
        value = root.findtext(key, "")
        if re.fullmatch(uuid if key == "uuid" else "[0-9]+", value):
            ET.SubElement(safe, key).text = value
    devices = ET.SubElement(safe, "devices")
    for key in ("interface", "disk"):
        for target in root.findall("devices/" + key + "/target"):
            name = target.get("dev", "")
            if re.fullmatch(r"(?:vnet|tap)[0-9]+|[vsh]d[a-z]+", name):
                ET.SubElement(ET.SubElement(devices, key), "target", dev=name)
    print(ET.tostring(safe, encoding="unicode"))
elif kind == "virsh.domuuid" and re.fullmatch(uuid, text):
    print(text)
elif kind == "virsh.domstate" and re.fullmatch(r"[a-z ]{1,30}", text):
    print(text)
elif kind == "virsh.dominfo":
    for line in text.splitlines():
        if re.fullmatch(r"(?:Id|CPU\(s\)|Max memory|Used memory|CPU time):\s+[0-9.]+(?: KiB|s)?", line):
            print(line)
else:
    sys.exit(1)
' "$1"
}

hangctl__save_cmd_output() {
  local vm="$1" incident_id="$2" kind="$3" timeout_sec="$4" outfile="$5"
  shift 5
  [[ "$1" == -- ]] || return 2
  shift
  local out='' rc=0 result
  out="$(set -o pipefail
    LC_ALL=C timeout -k 1 "$timeout_sec" "$@" 2>/dev/null | hangctl__safe_evidence "$kind" 2>/dev/null
  )" || rc=$?
  result="$(hangctl__result_from_rc "$rc")"
  if [[ "$rc" == 0 ]]; then
    hangctl__write_file "$outfile" "$out" || return 1
  else
    out=''
  fi
  hangctl_log_event evidence evidence.item "$result" "$vm" "$incident_id" "$rc" \
    "kind=$kind bytes=${#out} path_url=${outfile// /%20}"
}

hangctl_fs_free_gb() {
  # usage: hangctl_fs_free_gb <path>
  local p="${1-}"
  [[ -z "${p}" ]] && p="/"
  if ! command -v df >/dev/null 2>&1; then
    echo "0"
    return 0
  fi
  # df -BG: Avail column as e.g. "123G"
  df -BG "${p}" 2>/dev/null | awk 'NR==2 {gsub(/G/,"",$4); print $4}' | head -n 1
}

hangctl_collect_evidence_pre_action() {
  # usage:
  #   hangctl_collect_evidence_pre_action <vm> <incident_id> <reason> <domstate> <stuck_sec> <qmp_status>
  local vm="${1-}"
  local incident_id="${2-}"
  local reason="${3-}"
  local domstate="${4-}"
  local stuck_sec="${5-}"
  local qmp_status="${6-}"

  if [[ "${HANGCTL_EVIDENCE_ENABLE-1}" != "1" ]]; then
    hangctl_log_event "evidence" "evidence.start" "skip" "${vm}" "${incident_id}" "" "reason=disabled"
    return 0
  fi

  local edir
  edir="$(hangctl_evidence_dir "${vm}" "${incident_id}")"
  (umask 077; mkdir -p "$edir") || return 1

  local t
  t="${HANGCTL_EVIDENCE_TIMEOUT_SEC-3}"
  local jsec
  jsec="${HANGCTL_EVIDENCE_JOURNAL_SEC-180}"
  local edir_url
  edir_url="${edir// /%20}"

  hangctl_log_event "evidence" "evidence.start" "ok" "${vm}" "${incident_id}" "" \
    "evidence_dir_url=${edir_url} timeout_sec=${t} journal_sec=${jsec}"

  hangctl__write_file "${edir}/meta.txt" \
    "vm=${vm}
incident_id=${incident_id}
reason=${reason}
domstate=${domstate}
stuck_sec=${stuck_sec}
qmp_status=${qmp_status}
policy=${HANGCTL_POLICY}
dry_run=${HANGCTL_DRY_RUN}
ts=$(date -Is)
scan_id=$(hangctl_get_scan_id)" || return 1
  hangctl_log_event "evidence" "evidence.item" "ok" "${vm}" "${incident_id}" "" \
    "kind=meta path_url=${edir_url}/meta.txt"

  hangctl__save_cmd_output "${vm}" "${incident_id}" "virsh.dominfo" "${t}" "${edir}/virsh.dominfo.txt" -- \
    virsh -c qemu:///system dominfo "${vm}"
  hangctl__save_cmd_output "${vm}" "${incident_id}" "virsh.domuuid" "${t}" "${edir}/virsh.domuuid.txt" -- \
    virsh -c qemu:///system domuuid "${vm}"
  hangctl__save_cmd_output "${vm}" "${incident_id}" "virsh.domstate" "${t}" "${edir}/virsh.domstate.txt" -- \
    virsh -c qemu:///system domstate "${vm}"

  if [[ "${HANGCTL_EVIDENCE_DUMPXML-1}" == "1" ]]; then
    hangctl__save_cmd_output "${vm}" "${incident_id}" "virsh.dumpxml" "${t}" "${edir}/virsh.dumpxml.xml" -- \
      virsh -c qemu:///system dumpxml "${vm}"
  else
    hangctl_log_event "evidence" "evidence.item" "skip" "${vm}" "${incident_id}" "" "kind=virsh.dumpxml reason=disabled"
  fi

  [[ "$jsec" =~ ^[0-9]+$ ]] || return 1
  local since="$jsec seconds ago"
  hangctl__save_cmd_output "${vm}" "${incident_id}" "journal.libvirtd" "${t}" "${edir}/journal.libvirtd.txt" -- \
    journalctl -u libvirtd --since "$since" --no-pager -n 128 -o json --output-fields=PRIORITY,_PID,MESSAGE

  hangctl_log_event "evidence" "evidence.end" "ok" "${vm}" "${incident_id}" "" \
    "evidence_dir_url=${edir_url}"
  return 0
}

hangctl_collect_dump_pre_action() {
  # usage:
  #   hangctl_collect_dump_pre_action <vm> <incident_id> <out_dump_path> <out_sha256> <out_bytes> <identity>
  local vm="${1-}"
  local incident_id="${2-}"
  local -n _out_dump_path="${3}"
  local -n _out_sha256="${4}"
  local -n _out_bytes="${5}"

  _out_dump_path=""
  _out_sha256=""
  _out_bytes="0"

  local expected="${6-}" dump_mode="${HANGCTL_DUMP_MODE:-live}"
  if [[ "${HANGCTL_DRY_RUN:-}" != 0 || "${HANGCTL_DUMP_ENABLE:-}" != 1 ]]; then
    hangctl_log_event evidence dump.start skip "$vm" "$incident_id" '' 'reason=disabled'
    return 0
  fi
  if [[ "$dump_mode" != live || -z "$expected" ]]; then
    hangctl_log_event evidence dump.start skip "$vm" "$incident_id" '' 'reason=dump_not_authorized'
    return 1
  fi
  local dump_base="${HANGCTL_DUMP_DIR:-/var/lib/libvirt/dump}" free_gb need_gb
  need_gb="${HANGCTL_DUMP_MIN_FREE_GB:-10}"
  free_gb="$(hangctl_fs_free_gb "$dump_base")" || free_gb=''
  if [[ ! "$free_gb" =~ ^[0-9]+$ || ! "$need_gb" =~ ^[0-9]+$ ]] || (( free_gb < need_gb )); then
    hangctl_log_event evidence dump.start skip "$vm" "$incident_id" '' \
      "reason=disk_low_or_unknown free_gb=$free_gb min_free_gb=$need_gb"
    return 1
  fi
  local ddir dump_result_path tout="${HANGCTL_DUMP_TIMEOUT_SEC:-60}" rc=0
  ddir="$(hangctl_dump_dir_for_incident "$vm" "$incident_id")" || return 1
  [[ "$tout" =~ ^[1-9][0-9]*$ && -n "$ddir" ]] || return 1
  local slot_rc=0
  hangctl__reserve_dump_slot || slot_rc=$?
  case "$slot_rc" in
    0) ;;
    1)
      hangctl_log_event evidence dump.start skip "$vm" "$incident_id" '' 'reason=rate_limited'
      return 0 ;;
    *)
      hangctl_log_event evidence dump.start fail "$vm" "$incident_id" '' 'reason=quota_unavailable'
      return 1 ;;
  esac
  (umask 077; mkdir -p "$ddir") || return 1
  dump_result_path="$ddir/memdump.bin"
  [[ ! -e "$dump_result_path" && ! -L "$dump_result_path" ]] || return 1
  hangctl_log_event evidence dump.start ok "$vm" "$incident_id" '' \
    "dump_dir_url=${ddir// /%20} mode=live timeout_sec=$tout min_free_gb=$need_gb free_gb=$free_gb" || return 1

  # File growth can pause while libvirt still owns a job. Only an actual
  # successful exit and a nonempty dump count as completion.
  timeout -k 5 "$tout" virsh -c qemu:///system dump --memory-only --live \
    "${expected%%:*}" "$dump_result_path" >/dev/null 2>&1 || rc=$?
  if [[ "$rc" != 0 || ! -s "$dump_result_path" ]]; then
    [[ "$rc" != 0 ]] || rc=1
    hangctl_log_event evidence dump.end "$(hangctl__result_from_rc "$rc")" "$vm" "$incident_id" "$rc" \
      "dump_path_url=${dump_result_path// /%20} mode=live timeout_sec=$tout"
    return 1
  fi
  local dump_size dump_digest=''
  dump_size="$(stat -c %s -- "$dump_result_path")" || return 1
  if [[ "${HANGCTL_DUMP_SHA256:-1}" == 1 ]]; then
    dump_digest="$(sha256sum -- "$dump_result_path")" || return 1
    dump_digest="${dump_digest%% *}"
  fi

  _out_dump_path="${dump_result_path}"
  _out_sha256="${dump_digest}"
  _out_bytes="${dump_size}"

  hangctl_log_event "evidence" "dump.file" "ok" "${vm}" "${incident_id}" "" \
    "dump_path_url=${dump_result_path// /%20} mode=${dump_mode} bytes=${dump_size} sha256=${dump_digest}"

  # write pointer under evidence dir
  local edir
  edir="$(hangctl_evidence_dir "${vm}" "${incident_id}")"
  (umask 077; mkdir -p "$edir") || return 1
  hangctl__write_file "${edir}/dump.pointer" \
    "dump_path=${dump_result_path}
bytes=${dump_size}
sha256=${dump_digest}
ts=$(date -Is)
scan_id=$(hangctl_get_scan_id)
incident_id=${incident_id}
vm=${vm}" || return 1
  local pointer_path pointer_url
  pointer_path="${edir}/dump.pointer"
  pointer_url="${pointer_path// /%20}"
  hangctl_log_event "evidence" "evidence.item" "ok" "${vm}" "${incident_id}" "" \
    "kind=dump.pointer path_url=${pointer_url}"

  hangctl_log_event "evidence" "dump.end" "ok" "${vm}" "${incident_id}" "" \
    "dump_path_url=${dump_result_path// /%20} mode=${dump_mode} bytes=${dump_size}"
  return 0
}
