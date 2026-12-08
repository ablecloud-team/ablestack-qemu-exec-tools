# SPDX-License-Identifier: Apache-2.0
# shellcheck shell=bash
# Cloud-managed FT owns these generations. The caller holds the VM lifecycle lock.

ftctl_xcolo_overlay_gc_managed() {
  [[ "${FTCTL_DRY_RUN:-0}" != 1 && "${FTCTL_PROFILE_MODE:-}" == ft &&
     "${FTCTL_PROFILE_PROVISIONING_BACKEND:-}" == cloud-managed &&
     "${FTCTL_PROFILE_SECONDARY_URI:-}" == qemu+ssh://* ]]
}

ftctl_xcolo_overlay_gc_call() {
  local vm="$1" operation="$2" argument="${3-}" uri="${4-}"
  python3 "${FTCTL_LIB_BASE}/ftctl/xcolo_overlay_gc.py" "${FTCTL_BLOCKCOPY_TARGET_BASE_DIR}" \
    "${FTCTL_XML_BACKUP_DIR}" "${FTCTL_STATE_DIR}" "${FTCTL_SELF_BIN}" "${vm}" \
    "${operation}" "${argument}" "${uri}"
}

ftctl_xcolo_overlay_gc_best_effort() {
  local vm="$1" operation="$2" argument="${3-}" uri="${4-}"
  local result
  if ! result="$(ftctl_xcolo_overlay_gc_call "${vm}" "${operation}" "${argument}" "${uri}")"; then
    ftctl_log_event colo overlay_gc.record warn "${vm}" "" "operation=${operation} reason=record_deferred"
    return 1
  fi
}

ftctl_xcolo_overlay_gc_begin() {
  local vm="$1" primary_xml="$2" standby_xml="$3" plan="$4" generation context result
  ftctl_xcolo_overlay_gc_managed || return 0
  generation="$(ftctl_state_get "${vm}" xcolo_overlay_generation 2>/dev/null || true)"
  [[ "${generation}" == "protect-${vm}-"* ]] || return 0
  ftctl_xcolo_overlay_gc_call "${vm}" check-reuse "${generation}" >/dev/null || return 1
  context="$(python3 - "${generation}" "${primary_xml}" "${standby_xml}" "${plan}" <<'PYTHON'
import json
from sys import argv
from xml.etree import ElementTree as ET
primary, standby = (ET.parse(path).getroot() for path in argv[2:4])
print(json.dumps(dict(generation=argv[1], source_uuid=primary.findtext("uuid"),
                      standby=standby.findtext("name"), standby_uuid=standby.findtext("uuid"),
                      targets=[row.split("|")[0] for row in argv[4].split(";") if row])))
PYTHON
  )" || return 1
  if ! result="$(ftctl_xcolo_overlay_gc_call "${vm}" begin "${context}" "${FTCTL_PROFILE_SECONDARY_URI}")"; then
    if jq -e '.reason == "generation_not_reusable"' <<< "${result}" >/dev/null 2>&1; then
      return 1
    fi
    ftctl_log_event colo overlay_gc.record warn "${vm}" "" "operation=begin reason=record_deferred"
  fi
}

ftctl_xcolo_overlay_gc_generation_event() {
  local vm="$1" operation="$2" generation="${3-}"
  ftctl_xcolo_overlay_gc_managed || return 0
  [[ -n "${generation}" ]] || generation="$(ftctl_state_get "${vm}" xcolo_overlay_generation 2>/dev/null || true)"
  [[ "${generation}" == "protect-${vm}-"* ]] || return 0
  ftctl_xcolo_overlay_gc_best_effort "${vm}" "${operation}" "${generation}" || return 1
}

ftctl_xcolo_overlay_gc_reconcile() {
  local vm="${1-}" queue name result row generation status
  if [[ -z "${vm}" ]]; then
    queue="$(ftctl_xcolo_overlay_gc_call "" queued-vms)" || return 1
    while IFS= read -r name; do
      "${FTCTL_SELF_BIN}" overlay-gc --vm "${name}" --operation reconcile --json || true
    done < <(jq -r '.vms[]' <<< "${queue}" | head -32)
    return 0
  fi
  result="$(ftctl_xcolo_overlay_gc_call "${vm}" reconcile)" || return 1
  while IFS= read -r row; do
    generation="$(jq -r '.generation' <<< "${row}")"
    status="$(jq -r '.result' <<< "${row}")"
    if [[ "${status}" == reclaimed ]]; then
      ftctl_log_event colo overlay_gc.reclaim ok "${vm}" "" \
        "generation=${generation} files=$(jq -r '.primary.files + .secondary.files' <<< "${row}") bytes=$(jq -r '.primary.reclaimed_bytes + .secondary.reclaimed_bytes' <<< "${row}")"
    else
      ftctl_log_event colo overlay_gc.reclaim skip "${vm}" "" "generation=${generation} reason=reference_or_peer_check_deferred"
    fi
  done < <(jq -c '.items[]' <<< "${result}")
  printf '%s\n' "${result}"
}
