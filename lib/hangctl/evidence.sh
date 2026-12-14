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

HANGCTL__DUMP_COUNT_THIS_SCAN=0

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
  mkdir -p "${dir}" 2>/dev/null || true
  printf "%s\n" "${content}" > "${path}"
}

hangctl__save_cmd_output() {
  # usage:
  #   hangctl__save_cmd_output <vm> <incident_id> <kind> <timeout_sec> <outfile> -- <cmd...>
  local vm="${1-}"
  local incident_id="${2-}"
  local kind="${3-}"
  local timeout_sec="${4-}"
  local outfile="${5-}"
  shift 5
  if [[ "${1-}" != "--" ]]; then
    hangctl_log_event "evidence" "evidence.item" "fail" "${vm}" "${incident_id}" "2" "kind=${kind} reason=invalid_args"
    return 2
  fi
  shift

  local out err rc
  out=""; err=""; rc=0
  hangctl_cmd_run "${timeout_sec}" out err rc -- "$@" || true

  # journalctl sometimes returns rc=1 when no entries are available; treat as warn/ok (not a hard fail)
  if [[ "${kind}" == journal.* && "${rc}" == "1" ]]; then
    # keep files for evidence, but mark as warn so pipeline is not interrupted
    rc=0
  fi

  hangctl__write_file "${outfile}" "${out}"
  if [[ -n "${err}" ]]; then
    hangctl__write_file "${outfile}.err" "${err}"
  fi

  local result
  result="$(hangctl__result_from_rc "${rc}")"
  local sz
  sz="$(wc -c < "${outfile}" 2>/dev/null | xargs || echo 0)"
  local path_url
  path_url="${outfile// /%20}"
  hangctl_log_event "evidence" "evidence.item" "${result}" "${vm}" "${incident_id}" "${rc}" \
    "kind=${kind} bytes=${sz} path_url=${path_url}"
  return 0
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
  mkdir -p "${edir}" 2>/dev/null || true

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
scan_id=$(hangctl_get_scan_id)"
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

  local since="now-${jsec} seconds"
  hangctl__save_cmd_output "${vm}" "${incident_id}" "journal.libvirtd" "${t}" "${edir}/journal.libvirtd.txt" -- \
    journalctl -u libvirtd --since "${since}" --no-pager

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
  if (( HANGCTL__DUMP_COUNT_THIS_SCAN >= ${HANGCTL_DUMP_MAX_PER_SCAN:-1} )); then
    hangctl_log_event evidence dump.start skip "$vm" "$incident_id" '' 'reason=rate_limited'
    return 0
  fi

  local dump_base="${HANGCTL_DUMP_DIR:-/var/lib/libvirt/dump}" free_gb need_gb
  need_gb="${HANGCTL_DUMP_MIN_FREE_GB:-10}"
  free_gb="$(hangctl_fs_free_gb "$dump_base")" || free_gb=''
  if [[ ! "$free_gb" =~ ^[0-9]+$ || ! "$need_gb" =~ ^[0-9]+$ ]] || (( free_gb < need_gb )); then
    hangctl_log_event evidence dump.start skip "$vm" "$incident_id" '' \
      "reason=disk_low_or_unknown free_gb=$free_gb min_free_gb=$need_gb"
    return 1
  fi
  local ddir dump_path tout="${HANGCTL_DUMP_TIMEOUT_SEC:-60}" rc=0
  ddir="$(hangctl_dump_dir_for_incident "$vm" "$incident_id")" || return 1
  [[ "$tout" =~ ^[1-9][0-9]*$ && -n "$ddir" ]] || return 1
  (umask 077; mkdir -p "$ddir") || return 1
  dump_path="$ddir/memdump.bin"
  [[ ! -e "$dump_path" && ! -L "$dump_path" ]] || return 1
  hangctl_log_event evidence dump.start ok "$vm" "$incident_id" '' \
    "dump_dir_url=${ddir// /%20} mode=live timeout_sec=$tout min_free_gb=$need_gb free_gb=$free_gb" || return 1

  # File growth can pause while libvirt still owns a job. Only an actual
  # successful exit and a nonempty dump count as completion.
  timeout -k 5 "$tout" virsh -c qemu:///system dump --memory-only --live \
    "${expected%%:*}" "$dump_path" >/dev/null 2>&1 || rc=$?
  if [[ "$rc" != 0 || ! -s "$dump_path" ]]; then
    [[ "$rc" != 0 ]] || rc=1
    hangctl_log_event evidence dump.end "$(hangctl__result_from_rc "$rc")" "$vm" "$incident_id" "$rc" \
      "dump_path_url=${dump_path// /%20} mode=live timeout_sec=$tout"
    return 1
  fi
  local bytes sha=''
  bytes="$(stat -c %s -- "$dump_path")" || return 1
  if [[ "${HANGCTL_DUMP_SHA256:-1}" == 1 ]]; then
    sha="$(sha256sum -- "$dump_path")" || return 1
    sha="${sha%% *}"
  fi

  _out_dump_path="${dump_path}"
  _out_sha256="${sha}"
  _out_bytes="${bytes}"

  HANGCTL__DUMP_COUNT_THIS_SCAN="$((HANGCTL__DUMP_COUNT_THIS_SCAN + 1))"

  hangctl_log_event "evidence" "dump.file" "ok" "${vm}" "${incident_id}" "" \
    "dump_path_url=${dump_path// /%20} mode=${dump_mode} bytes=${bytes} sha256=${sha}"

  # write pointer under evidence dir
  local edir
  edir="$(hangctl_evidence_dir "${vm}" "${incident_id}")"
  mkdir -p "${edir}" 2>/dev/null || true
  hangctl__write_file "${edir}/dump.pointer" \
    "dump_path=${dump_path}
bytes=${bytes}
sha256=${sha}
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
    "dump_path_url=${dump_path// /%20} mode=${dump_mode} bytes=${bytes}"
  return 0
}
