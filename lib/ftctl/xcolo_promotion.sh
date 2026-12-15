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

# The privileged caller supplies a verified source host or source VM fence.
# This host only controls its local secondary and verifies its live generation.
ftctl_xcolo_promotion_reply() {
  local result="${1}" reason="${2}" standby="${3}" operation="${4-}" role="${5-unknown}"
  jq -cn --arg result "${result}" --arg reason "${reason}" --arg vm "${standby}" \
    --arg operation "${operation}" --arg role "${role}" \
    '{command:"promote-secondary",result:$result,reason:$reason,vm:$vm,operation_id:$operation,colo_role:$role}
      + if $result=="ok" then {mode:"ft",protection_state:"failed_over",transport_state:"colo_failover",active_side:"secondary"} else {} end'
}

ftctl_xcolo_promotion_completed() {
  local standby="${1}" qmp_reply="" rc=0 status=""
  ftctl_xcolo_qmp "qemu:///system" "${standby}" '{"execute":"query-colo-status"}' qmp_reply rc
  [[ "${rc}" == "0" && -n "${qmp_reply}" ]] || return 1
  jq -e '.return.mode == "none" and .return["last-mode"] == "secondary" and .return.reason == "request"' \
    <<< "${qmp_reply}" >/dev/null 2>&1 || return 1
  ftctl_xcolo_query_status_name "qemu:///system" "${standby}" status && [[ "${status}" == "running" ]]
}

ftctl_xcolo_promotion_trusted_request() {
  local request="${1}" ownership
  [[ "${EUID}" == "0" && -f "${request}" && ! -L "${request}" ]] || return 1
  ownership="$(stat -c '%u:%a' -- "${request}")" || return 1
  [[ "${ownership}" == "0:600" || "${ownership}" == "0:400" ]]
}

ftctl_xcolo_finalize_manual_receipt() {
  local receipt="$1" operation="$2" tmp
  if ! jq -e '.fence.method=="manual_block"' "$receipt" >/dev/null; then return 0; fi
  tmp="$(mktemp -- "$receipt.XXXXXXXX")" || return 1
  if jq -e --arg id "$operation" 'select(.operation_id==$id and .secondary_process!=null)
      | .promotion_state="promoted"' "$receipt" >"$tmp" &&
      sync -f "$tmp" && mv -fT -- "$tmp" "$receipt" && sync -f "${receipt%/*}"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

ftctl_xcolo_promote_secondary() (
  local standby="${1-}" request="${2-}" manifest source target uuid source_host generation operation fenced_at
  local now lock receipt_dir receipt existing qmp_reply="" rc=0 role="" migration="" temp path_uuid="" _lookup_error=""
  local field uuid_pattern='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
  if ! ftctl_xcolo_promotion_trusted_request "${request}"; then
    ftctl_xcolo_promotion_reply fail untrusted_request "${standby}"
    return 1
  fi
  if ! manifest="$(jq -sce '
      def uuid: type == "string" and test("^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$");
      select(length == 1) | .[0]
      | select(.fence.source_host_uuid == .source_host_uuid and (.fence.observed_at | type) == "number")
      | select(
          (.fence.state == "confirmed_off" and .fence.method == "out_of_band") or
          (((.fence.state=="vm_stopped_fenced" and .fence.method=="libvirt_hook") or
            (.fence.state=="manual_stopped_fenced" and .fence.method=="manual_block")) and
           .fence.source_vm == .source_vm and .fence.source_vm_uuid == .secondary_uuid and
           .fence.generation == .generation and (.fence.boot_id | uuid) and (.fence.fence_id | uuid) and
           (.fence.stopped_at | type) == "number" and .fence.stopped_at <= .fence.observed_at))
      | {source_vm, secondary_vm, secondary_uuid, source_host_uuid, generation, operation_id,
          fence: (.fence | {state,method,source_host_uuid,observed_at,source_vm,source_vm_uuid,generation,boot_id,fence_id,stopped_at} | with_entries(select(.value != null)))}
      | select([.source_vm,.secondary_vm,.secondary_uuid,.source_host_uuid,.generation,.operation_id] |
        all(type=="string" and test("^[A-Za-z0-9_.-]{1,170}$")))
    ' "${request}")"; then
    ftctl_xcolo_promotion_reply fail unconfirmed_source_fence "${standby}"
    return 1
  fi
  field="$(jq -r '[.source_vm,.secondary_vm,.secondary_uuid,.source_host_uuid,.generation,.operation_id,.fence.observed_at]|@tsv' <<< "${manifest}")"
  IFS=$'\t' read -r source target uuid source_host generation operation fenced_at <<< "${field}"
  if [[ "${standby}" != "${target}" || "${standby}" == "${source}" ||
        ! "${uuid}" =~ ${uuid_pattern} || ! "${source_host}" =~ ${uuid_pattern} || ! "${operation}" =~ ${uuid_pattern} ||
        "${generation}" != "protect-${source}-"* || ! "${fenced_at}" =~ ^[0-9]{1,12}$ ]]; then
    ftctl_xcolo_promotion_reply fail invalid_promotion_identity "${standby}" "${operation}"
    return 1
  fi
  if [[ "${FTCTL_DRY_RUN}" == "1" ]]; then
    ftctl_xcolo_promotion_reply skip dry_run "${standby}" "${operation}"
    return 0
  fi

  lock="$(ftctl_lock_path_for_command "failover" "${source}")"
  CLI_COMMAND="failover" CLI_VM="${standby}" ftctl_lock_acquire "${lock}" >/dev/null || {
    ftctl_xcolo_promotion_reply fail promotion_locked "${standby}" "${operation}"
    return 1
  }
  trap ftctl_lock_release EXIT
  if ! ftctl_xcolo_overlay_gc_call "${source}" check-reuse "${generation}" >/dev/null; then
    ftctl_xcolo_promotion_reply fail generation_already_retired "${standby}" "${operation}"
    return 1
  fi
  ftctl_virsh 5 path_uuid _lookup_error rc -- -c "qemu:///system" domuuid "${standby}" || true
  if [[ "${rc}" != "0" || "${path_uuid}" != "${uuid}" ]]; then
    ftctl_xcolo_promotion_reply fail secondary_identity_mismatch "${standby}" "${operation}"
    return 1
  fi

  receipt_dir="${FTCTL_XML_BACKUP_DIR}/target-promotions"
  receipt="${receipt_dir}/${uuid}.json"
  if [[ -f "${receipt}" ]]; then
    if ! existing="$(jq -ce 'select(type=="object" and (.operation_id | type)=="string" and (.generation | type)=="string")' "${receipt}")"; then
      ftctl_xcolo_promotion_reply fail invalid_promotion_receipt "${standby}" "${operation}"
      return 1
    fi
    if [[ "$(jq -r '.generation' <<< "${existing}")" == "${generation}" ]]; then
      if [[ "$(jq -r '.operation_id' <<< "${existing}")" != "${operation}" ||
            "$(jq -r '.source_host_uuid' <<< "${existing}")" != "${source_host}" ]]; then
        ftctl_xcolo_promotion_reply fail generation_already_claimed "${standby}" "${operation}"
        return 1
      fi
      if ftctl_xcolo_promotion_completed "${standby}"; then
        ftctl_xcolo_finalize_manual_receipt "$receipt" "$operation" || return 1
        ftctl_xcolo_promotion_reply ok already_promoted "${standby}" "${operation}" promoted-secondary
        return 0
      fi
      ftctl_xcolo_promotion_reply pending previous_request_unconfirmed "${standby}" "${operation}"
      return 1
    fi
  fi

  now="$(date +%s)"
  if (( now - 10#${fenced_at} > 180 || 10#${fenced_at} - now > 5 )); then
    ftctl_xcolo_promotion_reply fail stale_source_fence "${standby}" "${operation}"
    return 1
  fi
  ftctl_xcolo_query_colo_mode "qemu:///system" "${standby}" role || true
  ftctl_xcolo_query_migrate_status "qemu:///system" "${standby}" migration || true
  if [[ "${role}" != "secondary" || "${migration}" != "colo" ]]; then
    ftctl_xcolo_promotion_reply fail secondary_not_ready "${standby}" "${operation}" "${role:-unknown}"
    return 1
  fi
  ftctl_xcolo_qmp "qemu:///system" "${standby}" '{"execute":"query-named-block-nodes"}' qmp_reply rc
  if [[ "${rc}" != "0" || -z "${qmp_reply}" ]] || ! jq -e --arg generation "/xcolo/${generation}/" '
      [.return[] | select((."node-name" // "") | test("^ftctl-active-[^-]+$"))]
      | length > 0 and all((.file // "") | contains($generation))
    ' <<< "${qmp_reply}" >/dev/null 2>&1; then
    ftctl_xcolo_promotion_reply fail secondary_generation_mismatch "${standby}" "${operation}" "${role}"
    return 1
  fi
  local process=""
  if process="$(PYTHONPATH="${BASH_SOURCE[0]%/*}" python3 - "${standby}" 2>/dev/null <<'PYTHON'
import json
import sys
from xcolo_release import Domain, process_identity

print(json.dumps(process_identity(Domain("qemu:///system", sys.argv[1]))))
PYTHON
)" && [[ -n "${process}" ]]; then
    manifest="$(jq -c --argjson process "${process}" '.secondary_process=$process' <<< "${manifest}")" || return 1
  fi
  if jq -e '.fence.method=="manual_block"' <<<"$manifest" >/dev/null && [[ -z "$process" ]]; then
    ftctl_xcolo_promotion_reply fail secondary_process_unconfirmed "$standby" "$operation"
    return 1
  fi
  if ! install -d -m 0700 -- "${receipt_dir}" ||
      ! temp="$(mktemp -- "${receipt}.XXXXXXXX")" ||
      ! printf '%s\n' "${manifest}" > "${temp}" ||
      ! sync -f "${temp}" || ! mv -fT -- "${temp}" "${receipt}" || ! sync -f "${receipt_dir}"; then
    [[ -z "${temp:-}" ]] || rm -f -- "${temp}"
    ftctl_xcolo_promotion_reply fail unable_to_record_promotion "${standby}" "${operation}" "${role}"
    return 1
  fi

  ftctl_xcolo_qmp_require_ok "qemu:///system" "${standby}" '{"execute":"nbd-server-stop"}' \
    "failover" "secondary.target_nbd_server_stop" || true
  ftctl_xcolo_qmp_require_ok "qemu:///system" "${standby}" '{"execute":"x-colo-lost-heartbeat"}' \
    "failover" "secondary.target_promotion" || true
  local attempt
  for ((attempt=0; attempt<8; attempt++)); do
    if ftctl_xcolo_promotion_completed "${standby}"; then
      ftctl_xcolo_finalize_manual_receipt "$receipt" "$operation" || {
        ftctl_xcolo_promotion_reply pending promotion_commit_unconfirmed "$standby" "$operation"
        return 1
      }
      ftctl_log_event "failover" "xcolo.target_promotion" "ok" "${standby}" "" "generation=${generation} operation=${operation}"
      ftctl_xcolo_promotion_reply ok promoted "${standby}" "${operation}" promoted-secondary
      return 0
    fi
    sleep 1
  done
  ftctl_xcolo_promotion_reply pending promotion_not_confirmed "${standby}" "${operation}"
  return 1
)
