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

ftctl_state_vm_key() {
  local vm="${1-}"
  echo "${vm//[^a-zA-Z0-9_.-]/_}"
}

ftctl_state_path() {
  local vm="${1-}"
  echo "${FTCTL_STATE_DIR}/$(ftctl_state_vm_key "${vm}").state"
}

ftctl_state_check_path() {
  local vm="${1-}"
  echo "$(ftctl_state_path "${vm}").check.json"
}

ftctl_state_health_path() {
  echo "${FTCTL_STATE_DIR}/health.json"
}

ftctl_state_read_kv() {
  local path="${1-}"
  local key="${2-}"
  [[ -f "${path}" ]] || return 1
  awk -F= -v k="${key}" '$1==k {sub(/^[^=]+=/,""); print; found=1; exit} END{if (!found) exit 1}' "${path}"
}

ftctl_state_write_kv_all() {
  local path="${1-}"
  shift
  local tmp
  tmp="$(mktemp -t ftctl.state.XXXXXX)"
  while (($#)); do
    printf "%s\n" "$1" >> "${tmp}"
    shift
  done
  mv -f "${tmp}" "${path}"
  chmod 0644 "${path}" 2>/dev/null || true
}

ftctl_state_set_path() {
  local path="${1-}"
  local tmp key value
  shift
  [[ -n "${path}" ]] || return 1
  mkdir -p "$(dirname "${path}")" 2>/dev/null || true
  tmp="$(mktemp -t ftctl.state.set.XXXXXX)"
  [[ -f "${path}" ]] && cp -f "${path}" "${tmp}"
  while (($#)); do
    key="${1%%=*}"
    value="${1#*=}"
    if grep -q "^${key}=" "${tmp}" 2>/dev/null; then
      sed -i "s#^${key}=.*#${key}=${value}#" "${tmp}"
    else
      printf "%s=%s\n" "${key}" "${value}" >> "${tmp}"
    fi
    shift
  done
  mv -f "${tmp}" "${path}"
  chmod 0644 "${path}" 2>/dev/null || true
}

ftctl_state_write_json_file() {
  local path="${1-}"
  local json="${2-}"
  local tmp parent
  [[ -n "${path}" ]] || return 1
  parent="$(dirname "${path}")"
  [[ -d "${parent}" ]] || mkdir -p "${parent}" 2>/dev/null || true
  tmp="$(mktemp -t ftctl.state.json.XXXXXX)"
  printf "%s\n" "${json}" > "${tmp}"
  mv -f "${tmp}" "${path}"
  chmod 0644 "${path}" 2>/dev/null || true
}

ftctl_state_exists() {
  local vm="${1-}"
  [[ -f "$(ftctl_state_path "${vm}")" ]]
}

ftctl_state_init_vm() {
  local vm="${1-}"
  local path
  path="$(ftctl_state_path "${vm}")"
  ftctl_state_write_kv_all "${path}" \
    "vm=${vm}" \
    "mode=${FTCTL_PROFILE_MODE}" \
    "profile=${FTCTL_PROFILE_NAME}" \
    "provisioning_backend=${FTCTL_PROFILE_PROVISIONING_BACKEND}" \
    "provisioning_state=${FTCTL_PROFILE_PROVISIONING_STATE}" \
    "primary_uri=${FTCTL_PROFILE_PRIMARY_URI}" \
    "secondary_uri=${FTCTL_PROFILE_SECONDARY_URI}" \
    "active_side=primary" \
    "protection_state=pairing" \
    "transport_state=initializing" \
    "fencing_state=clear" \
    "admin_state=active" \
    "rearm_count=0" \
    "failover_count=0" \
    "last_healthy_ts=$(ftctl_now_iso8601)" \
    "last_sync_ts=" \
    "last_rearm_ts=" \
    "transport_loss_since=" \
    "last_reconcile_ts=" \
    "last_error="
}

ftctl_state_set() {
  local vm="${1-}"
  local path
  shift
  path="$(ftctl_state_path "${vm}")"
  [[ -f "${path}" ]] || ftctl_state_init_vm "${vm}"
  ftctl_state_set_path "${path}" "$@"
}

ftctl_state_get() {
  local vm="${1-}"
  local key="${2-}"
  ftctl_state_read_kv "$(ftctl_state_path "${vm}")" "${key}"
}

ftctl_state_increment() {
  local vm="${1-}"
  local key="${2-}"
  local cur
  cur="$(ftctl_state_get "${vm}" "${key}" 2>/dev/null || echo "0")"
  [[ "${cur}" =~ ^[0-9]+$ ]] || cur="0"
  cur=$((cur + 1))
  ftctl_state_set "${vm}" "${key}=${cur}"
  echo "${cur}"
}

ftctl_state_pause_vm() {
  local vm="${1-}"
  ftctl_state_set "${vm}" "admin_state=paused"
  ftctl_log_event "state" "protection.pause" "ok" "${vm}" "" "admin_state=paused"
}

ftctl_state_resume_vm() {
  local vm="${1-}"
  ftctl_state_set "${vm}" "admin_state=active"
  ftctl_log_event "state" "protection.resume" "ok" "${vm}" "" "admin_state=active"
}

ftctl_state_qmp_block_job_devices() {
  local payload="${1-}"
  python3 -c 'import json,sys
try:
    data=json.load(sys.stdin)
except Exception:
    sys.exit(0)
for item in data.get("return", []) or []:
    device=item.get("device")
    if device:
        print(device)
' <<< "${payload}" 2>/dev/null || true
}

ftctl_state_qmp_payload_contains_path() {
  local payload="${1-}"
  local path="${2-}"
  [[ -n "${path}" ]] || return 1
  python3 -c 'import json
import sys

needle = sys.argv[1]

try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)

def contains(value):
    if isinstance(value, str):
        return needle in value
    if isinstance(value, dict):
        return any(contains(v) for v in value.values())
    if isinstance(value, list):
        return any(contains(v) for v in value)
    return False

sys.exit(0 if contains(data) else 1)
' "${path}" <<< "${payload}" >/dev/null 2>&1
}

ftctl_state_blockcopy_targets() {
  local vm="${1-}"
  local path line target

  path="$(ftctl_state_path "${vm}").blockcopy"
  [[ -f "${path}" ]] || return 0
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    target="${line%%|*}"
    [[ -n "${target}" ]] && printf '%s\n' "${target}"
  done < "${path}" | awk '!seen[$0]++'
}

ftctl_state_blockcopy_destinations() {
  local vm="${1-}"
  local path line dest

  for path in "$(ftctl_state_path "${vm}").blockcopy" "$(ftctl_state_path "${vm}").blockcopy.reverse"; do
    [[ -f "${path}" ]] || continue
    while IFS= read -r line; do
      [[ -n "${line}" ]] || continue
      IFS='|' read -r _ _ dest _ <<< "${line}"
      [[ -n "${dest}" ]] && printf '%s\n' "${dest}"
    done < "${path}"
  done | awk '!seen[$0]++'
}

ftctl_state_wait_block_jobs_released() {
  local vm="${1-}"
  local timeout_sec="${2:-${FTCTL_UNPROTECT_RELEASE_TIMEOUT_SEC:-180}}"
  local deadline now out="" err="" rc=0 remaining=""

  deadline=$(( $(ftctl_now_epoch) + timeout_sec ))
  while true; do
    ftctl_virsh "${FTCTL_BLOCKCOPY_WAIT_TIMEOUT_SEC:-30}" out err rc -- -c "${FTCTL_DEFAULT_PRIMARY_URI:-qemu:///system}" qemu-monitor-command "${vm}" --pretty '{"execute":"query-block-jobs"}' || true
    remaining="$(ftctl_state_qmp_block_job_devices "${out}")"
    if [[ -z "${remaining}" ]]; then
      ftctl_log_event "state" "protection.unprotect.block-jobs-released" "ok" "${vm}" "${rc}" ""
      return 0
    fi
    now="$(ftctl_now_epoch)"
    if (( now >= deadline )); then
      ftctl_log_event "state" "protection.unprotect.block-jobs-released" "timeout" "${vm}" "${rc}" "devices=$(tr '\n' ',' <<< "${remaining}" | sed 's/,$//')"
      echo "ERROR: block jobs still active for ${vm}: ${remaining}" >&2
      return 2
    fi
    sleep 1
  done
}

ftctl_state_wait_qmp_destinations_released() {
  local vm="${1-}"
  local timeout_sec="${2:-${FTCTL_UNPROTECT_RELEASE_TIMEOUT_SEC:-180}}"
  local deadline now out="" err="" rc=0 dest
  local -a destinations=()
  local -a pending=()

  mapfile -t destinations < <(ftctl_state_blockcopy_destinations "${vm}")
  ((${#destinations[@]})) || return 0

  deadline=$(( $(ftctl_now_epoch) + timeout_sec ))
  while true; do
    pending=()
    ftctl_virsh "${FTCTL_BLOCKCOPY_WAIT_TIMEOUT_SEC:-30}" out err rc -- -c "${FTCTL_DEFAULT_PRIMARY_URI:-qemu:///system}" qemu-monitor-command "${vm}" --pretty '{"execute":"query-named-block-nodes"}' || true
    for dest in "${destinations[@]}"; do
      [[ -n "${dest}" ]] || continue
      if ftctl_state_qmp_payload_contains_path "${out}" "${dest}"; then
        pending+=("${dest}")
      fi
    done
    if ((${#pending[@]} == 0)); then
      ftctl_log_event "state" "protection.unprotect.qmp-destinations-released" "ok" "${vm}" "${rc}" "count=${#destinations[@]}"
      return 0
    fi
    now="$(ftctl_now_epoch)"
    if (( now >= deadline )); then
      ftctl_log_event "state" "protection.unprotect.qmp-destinations-released" "timeout" "${vm}" "${rc}" "destinations=$(IFS=,; echo "${pending[*]}")"
      echo "ERROR: block nodes still reference FTCTL destinations for ${vm}: ${pending[*]}" >&2
      return 2
    fi
    sleep 1
  done
}

ftctl_state_unmap_local_krbd_destinations() {
  local vm="${1-}"
  local timeout_sec="${2:-${FTCTL_UNPROTECT_RELEASE_TIMEOUT_SEC:-180}}"
  local dest spec deadline now unmap_out unmap_count=0

  while IFS= read -r dest; do
    [[ "${dest}" == /dev/rbd/* ]] || continue
    spec="${dest#/dev/rbd/}"
    if [[ ! -b "${dest}" ]]; then
      ftctl_log_event "state" "protection.unprotect.rbd-unmap" "ok" "${vm}" "" "path=${dest} spec=${spec} already_unmapped=1"
      continue
    fi
    command -v rbd >/dev/null 2>&1 || {
      echo "ERROR: rbd CLI not found while releasing ${dest}" >&2
      return 2
    }
    deadline=$(( $(ftctl_now_epoch) + timeout_sec ))
    while [[ -b "${dest}" ]]; do
      unmap_out="$(rbd unmap "${dest}" 2>&1)" || true
      udevadm settle >/dev/null 2>&1 || true
      [[ ! -b "${dest}" ]] && break
      now="$(ftctl_now_epoch)"
      if (( now >= deadline )); then
        ftctl_log_event "state" "protection.unprotect.rbd-unmap" "timeout" "${vm}" "" "path=${dest} spec=${spec} message=${unmap_out}"
        echo "ERROR: unable to unmap FTCTL RBD destination ${dest}: ${unmap_out}" >&2
        return 2
      fi
      sleep 1
    done
    unmap_count=$((unmap_count + 1))
    ftctl_log_event "state" "protection.unprotect.rbd-unmap" "ok" "${vm}" "" "path=${dest} spec=${spec}"
  done < <(ftctl_state_blockcopy_destinations "${vm}")

  printf '%s\n' "${unmap_count}"
}

ftctl_state_cancel_block_jobs() {
  local vm="${1-}"
  local out="" err="" rc=0 device="" canceled=0

  ftctl_virsh "${FTCTL_BLOCKCOPY_WAIT_TIMEOUT_SEC:-30}" out err rc -- -c "${FTCTL_DEFAULT_PRIMARY_URI:-qemu:///system}" qemu-monitor-command "${vm}" --pretty '{"execute":"query-block-jobs"}' || true
  while IFS= read -r device; do
    [[ -n "${device}" ]] || continue
    canceled=$((canceled + 1))
    ftctl_virsh "${FTCTL_BLOCKCOPY_WAIT_TIMEOUT_SEC:-30}" out err rc -- -c "${FTCTL_DEFAULT_PRIMARY_URI:-qemu:///system}" qemu-monitor-command "${vm}" --pretty "{\"execute\":\"block-job-cancel\",\"arguments\":{\"device\":\"${device}\",\"force\":true}}" || true
    ftctl_log_event "state" "protection.unprotect.block-job-cancel" "$(ftctl_result_from_rc "${rc}")" "${vm}" "${rc}" "device=${device}"
  done < <(ftctl_state_qmp_block_job_devices "${out}")

  printf '%s\n' "${canceled}"
}

ftctl_state_release_remote_nbd_exports() {
  local vm="${1-}"

  [[ "${FTCTL_PROFILE_BACKEND_MODE:-}" == "remote-nbd" ]] || {
    printf 'false\n'
    return 0
  }
  if ! declare -F ftctl_blockcopy_stop_remote_nbd_exports >/dev/null 2>&1 ||
     ! declare -F ftctl_blockcopy_wait_remote_nbd_release >/dev/null 2>&1; then
    ftctl_state_set "${vm}" "last_error=remote_nbd_release_unsupported"
    ftctl_log_event "state" "protection.unprotect.remote-nbd-release" "fail" "${vm}" "" "reason=unsupported"
    echo "ERROR: remote-nbd release helpers are not available for ${vm}" >&2
    return 2
  fi

  ftctl_blockcopy_stop_remote_nbd_exports "${vm}" || {
    ftctl_state_set "${vm}" "last_error=remote_nbd_stop_failed"
    ftctl_log_event "state" "protection.unprotect.remote-nbd-stop" "fail" "${vm}" "" ""
    echo "ERROR: unable to stop remote-nbd exports for ${vm}" >&2
    return 2
  }
  ftctl_blockcopy_wait_remote_nbd_release "${vm}" || {
    ftctl_state_set "${vm}" "last_error=remote_nbd_release_timeout"
    ftctl_log_event "state" "protection.unprotect.remote-nbd-release" "fail" "${vm}" "" "reason=timeout"
    echo "ERROR: remote-nbd exports still active for ${vm}" >&2
    return 2
  }

  ftctl_log_event "state" "protection.unprotect.remote-nbd-release" "ok" "${vm}" "" ""
  printf 'true\n'
}

ftctl_state_remove_runtime_files() {
  local vm="${1-}"
  local retain_profile="${2-0}"
  local key
  key="$(ftctl_state_vm_key "${vm}")"

  if [[ "${retain_profile}" != "1" ]]; then
    rm -f "$(ftctl_profile_path "${vm}")" 2>/dev/null || true
  fi
  rm -f "${FTCTL_STATE_DIR}/${key}.state" \
    "${FTCTL_STATE_DIR}/${key}.state.check.json" \
    "${FTCTL_STATE_DIR}/${key}.state.blockcopy" \
    "${FTCTL_STATE_DIR}/${key}.state.blockcopy.reverse" \
    "${FTCTL_STATE_DIR}/${key}.state.blockcopy.progress" \
    "${FTCTL_STATE_DIR}/${key}.state.blockcopy.progress.event" \
    "${FTCTL_STATE_DIR}/${key}.state.xcolo" 2>/dev/null || true
  rm -rf "${FTCTL_RUN_DIR}/debug/blockcopy/${key}" 2>/dev/null || true
  rm -rf "${FTCTL_RUN_DIR}/debug/xcolo/${key}" 2>/dev/null || true
  rm -f "${FTCTL_RUN_DIR}/xml/${key}-"*.xml 2>/dev/null || true
  rm -rf "${FTCTL_XML_BACKUP_DIR}/${key}" 2>/dev/null || true
  rm -f "${FTCTL_XML_BACKUP_DIR}/${key}-"*.xml 2>/dev/null || true
}

ftctl_state_unprotect_add_warning() {
  local target_var="${1-}"
  local warning="${2-}"
  local current="${!target_var:-}"

  [[ -n "${target_var}" && -n "${warning}" ]] || return 0
  if [[ -n "${current}" ]]; then
    printf -v "${target_var}" '%s\n%s' "${current}" "${warning}"
  else
    printf -v "${target_var}" '%s' "${warning}"
  fi
}

ftctl_state_unprotect_warnings_json() {
  local warnings="${1-}"
  local line first="1"

  printf '['
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    [[ "${first}" == "1" ]] || printf ','
    first="0"
    printf '"%s"' "$(ftctl__json_escape "${line}")"
  done <<< "${warnings}"
  printf ']'
}

ftctl_state_unprotect_log_warnings() {
  local vm="${1-}"
  local warnings="${2-}"
  local line

  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    ftctl_log_event "state" "protection.unprotect.force-cleanup-warning" "warn" "${vm}" "" "warning=${line}"
  done <<< "${warnings}"
}

ftctl_state_cloud_ft_unprotect_blocker() (
  local vm="$1" secondary active_side runtime_secondary names="" err="" rc=0 nodes="" status=""
  local -a overlays
  secondary="$(ftctl_profile_secondary_vm_name_resolved "${vm}")"
  active_side="$(ftctl_state_get "${vm}" active_side 2>/dev/null || true)"
  runtime_secondary="$(ftctl_state_get "${vm}" secondary_vm_name 2>/dev/null || true)"
  if [[ -n "${active_side}" && "${active_side}" != "primary" ]]; then
    printf '%s\n' active_side_not_primary
    return
  fi

  ftctl_virsh "${FTCTL_BLOCKCOPY_WAIT_TIMEOUT_SEC:-15}" names err rc -- \
    -c "${FTCTL_PROFILE_SECONDARY_URI}" list --name || true
  if [[ "${rc}" != "0" || -z "${secondary}" ]]; then
    printf '%s\n' secondary_unreachable
    return
  fi
  if grep -Fxq -- "${secondary}" <<< "${names}" ||
      { [[ -n "${runtime_secondary}" ]] && grep -Fxq -- "${runtime_secondary}" <<< "${names}"; }; then
    printf '%s\n' secondary_runtime_present
    return
  fi

  if ! ftctl_xcolo_query_status_name "${FTCTL_PROFILE_PRIMARY_URI}" "${vm}" status ||
      [[ "${status}" != "running" ]]; then
    printf '%s\n' primary_runtime_unconfirmed
    return
  fi
  ftctl_xcolo_qmp "${FTCTL_PROFILE_PRIMARY_URI}" "${vm}" \
    '{"execute":"query-named-block-nodes"}' nodes rc
  if [[ "${rc}" != "0" ]] || ! jq -e '.return | type == "array"' <<< "${nodes}" >/dev/null 2>&1; then
    printf '%s\n' primary_graph_unverifiable
    return
  fi
  if jq -e 'any(.return[]; (."node-name" // "") | test("^ftctl-(colo|primary-active|primary-parent)-"))' \
      <<< "${nodes}" >/dev/null; then
    # Planned standby maintenance can retain the verified bases without a COLO writer.
    if [[ "$(ftctl_state_get "${vm}" transport_state 2>/dev/null || true)" != "standby_maintenance" ]] ||
        ! python3 "${FTCTL_LIB_BASE}/ftctl/xcolo_live.py" verify-released "${vm}" \
          "$(ftctl_state_cloud_ft_released_definition "${vm}")" "$(ftctl_inventory_xml_backup_path "${vm}")/primary.xml" >/dev/null 2>&1; then
      printf '%s\n' primary_ft_disk_graph_present
      return
    fi
  fi
  # A restarted VM can appear clean while a prior overlay still contains writes.
  shopt -s nullglob
  overlays=( "$(ftctl_xcolo_block_runtime_dir "${vm}")"/primary-active*.qcow2 )
  if (( ${#overlays[@]} > 0 )); then
    # Legacy cold recovery: only accept a separately reconciled, independently
    # preserved disk set bound to this exact process and generation.
    if ! python3 "${FTCTL_LIB_BASE}/ftctl/xcolo_settlement.py" verify "$vm" \
        "$(ftctl_state_get "$vm" xcolo_overlay_generation)" "${FTCTL_BLOCKCOPY_TARGET_BASE_DIR}" \
        "${FTCTL_XML_BACKUP_DIR}" >/dev/null 2>&1; then
      printf '%s\n' primary_ft_overlay_unsettled
    fi
  fi
)

ftctl_state_release_cloud_ft_runtime() {
  local vm="$1" secondary secondary_xml secondary_uuid disk_plan dir target entry path format
  local remote_host="" remote_user="" remote_script out="" err="" rc=0
  local receipt
  local -a records volumes=() peer_files=() cutback=()

  secondary="$(ftctl_profile_secondary_vm_name_resolved "${vm}")"
  [[ "${secondary}" == "$(ftctl_state_get "${vm}" secondary_vm_name)" ]] || return 1
  secondary_xml="$(ftctl_state_get "${vm}" standby_xml_generated 2>/dev/null || true)"
  if [[ ! -f "${secondary_xml}" ]]; then
    secondary_xml="$(ftctl_inventory_xml_backup_path "${vm}")/standby.generated.xml"
  fi
  secondary_uuid="$(python3 -c 'import sys, xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
if root.findtext("name") != sys.argv[2]:
    raise SystemExit(1)
print(root.findtext("uuid") or "")' "${secondary_xml}" "${secondary}")" || return 1
  disk_plan="$(ftctl_state_get "${vm}" xcolo_disk_plan)" || return 1
  dir="$(ftctl_xcolo_block_runtime_dir "${vm}")" || return 1
  IFS=';' read -r -a records <<< "${disk_plan}"
  for entry in "${records[@]}"; do
    IFS='|' read -r target path format _ <<< "${entry}"
    [[ "${target}" =~ ^[A-Za-z0-9_]{1,10}$ && "${path}" == /* ]] || return 1
    volumes+=("${target}|${path}|${format}")
    peer_files+=("${dir}/secondary-active-${target}.qcow2" "${dir}/secondary-hidden-${target}.qcow2")
  done

  ftctl_blockcopy_remote_target_host_user remote_host remote_user || return 1
  receipt="$(ftctl_state_cloud_ft_released_definition "${vm}")"
  if [[ -s "${receipt}" ]] && jq -e '.live_cutback == true' "${receipt}" >/dev/null; then
    cutback=(--cutback-receipt "${receipt}")
  fi
  python3 "${FTCTL_LIB_BASE}/ftctl/xcolo_release.py" "${vm}" "${FTCTL_PROFILE_SECONDARY_URI}" \
    "${secondary}" "${secondary_uuid}" "${dir}" "${FTCTL_UNPROTECT_RELEASE_TIMEOUT_SEC:-180}" \
    "${FTCTL_PROFILE_XCOLO_NBD_NODE:-nbd0}" "${volumes[@]}" "${cutback[@]}" >/dev/null || return 1
  ftctl_xcolo_unmap_secondary_runtime_rbd "${vm}" || return 1

  # The peer domain has exited and these names belong to its verified generation.
  printf -v remote_script 'rm -f -- %q ' "${peer_files[0]}"
  for entry in "${peer_files[@]:1}"; do
    printf -v remote_script '%s%q ' "${remote_script}" "${entry}"
  done
  ftctl_blockcopy_remote_exec "${remote_host}" "${remote_user}" out err rc "${remote_script}" || true
  [[ "${rc}" == "0" ]] || {
    printf '%s\n' "${err:-secondary overlay removal failed}" >&2
    return 1
  }
  ftctl_xcolo_overlay_gc_generation_event "${vm}" released || true
}

ftctl_state_cloud_ft_released_definition() {
  printf '%s/.release/%s-runtime.json\n' "${FTCTL_XML_BACKUP_DIR}" "$(ftctl_state_vm_key "$1")"
}

ftctl_state_capture_released_definition() {
  local vm="$1" definition receipt
  definition="$(ftctl_inventory_xml_backup_path "${vm}")/primary.xml"
  receipt="$(ftctl_state_cloud_ft_released_definition "${vm}")"
  if [[ -f "${definition}" ]]; then
    python3 "${FTCTL_LIB_BASE}/ftctl/xcolo_live.py" capture "${vm}" "${receipt}" "${definition}" || {
      ftctl_log_event state protection.unprotect.live-definition warn "${vm}" "" "reason=definition_capture_failed"
      return 1
    }
  fi
}

ftctl_state_cloud_ft_release_receipt() {
  printf '%s/.release/%s.json\n' "${FTCTL_XML_BACKUP_DIR}" "$(ftctl_state_vm_key "$1")"
}

ftctl_state_write_cloud_ft_release_receipt() {
  local vm="$1" receipt="$2" required="$3" released="$4" tmp
  ftctl_ensure_dir "$(dirname "${receipt}")" "0700" || return 1
  tmp="$(mktemp "${receipt}.XXXXXXXX")" || return 1
  if jq -cn --arg vm "${vm}" --argjson required "${required}" --argjson released "${released}" \
      '{command:"unprotect",result:"ok",vm:$vm,forced:false,runtime_release_confirmed:true,
        remote_nbd_required:$required,remote_nbd_released:$released,warnings:[]}' > "${tmp}" &&
      mv -fT -- "${tmp}" "${receipt}"; then
    return 0
  fi
  rm -f -- "${tmp}"
  return 1
}

ftctl_state_unprotect_vm() {
  local vm="${1-}"
  local json="${2-0}"
  local force_cleanup="${3-0}"
  local retain_profile="${4-0}"
  local canceled unmapped remote_nbd_required remote_nbd_released result warnings rc forced_json warnings_json
  local blocker="" release_error="" runtime_release_confirmed="false" receipt

  warnings=""
  if [[ "${force_cleanup}" != "1" && "${FTCTL_DRY_RUN:-0}" != "1" && -n "${FTCTL_XML_BACKUP_DIR:-}" ]]; then
    receipt="$(ftctl_state_cloud_ft_release_receipt "${vm}")"
    if [[ ! -f "$(ftctl_profile_path "${vm}")" ]] && ! ftctl_state_exists "${vm}" &&
        jq -e --arg vm "${vm}" '.vm == $vm and .runtime_release_confirmed == true'           "${receipt}" >/dev/null 2>&1; then
      if [[ "${json}" == "1" ]]; then
        cat -- "${receipt}"
      else
        printf '%s: protection runtime already removed\n' "${vm}"
      fi
      return 0
    fi
  fi
  if [[ "${force_cleanup}" != "1" && "${FTCTL_PROFILE_MODE:-}" == "ft" &&
        "${FTCTL_PROFILE_PROVISIONING_BACKEND:-}" == "cloud-managed" &&
        "${FTCTL_DRY_RUN:-0}" != "1" ]]; then
    blocker="$(ftctl_state_cloud_ft_unprotect_blocker "${vm}")"
    if [[ "${blocker}" == "primary_ft_disk_graph_present" || "${blocker}" == "secondary_runtime_present" ]]; then
      if [[ -n "$(ftctl_state_get "${vm}" xcolo_disk_plan 2>/dev/null || true)" ]] &&
          release_error="$(ftctl_state_release_cloud_ft_runtime "${vm}" 2>&1)"; then
        blocker=""
      fi
    fi
    if [[ -n "${blocker}" ]]; then
      release_error="${release_error:-${blocker}}"
      ftctl_log_event state protection.unprotect.runtime-unverified fail "${vm}" "" \
        "reason=${blocker} detail=${release_error}"
      if [[ "${json}" == "1" ]]; then
        printf '{"command":"unprotect","result":"fail","vm":"%s","runtime_release_confirmed":false,"reason":"%s","details":"%s"}\n' \
          "$(ftctl__json_escape "${vm}")" "${blocker}" "$(ftctl__json_escape "${release_error}")"
      else
        printf 'ERROR: FT runtime release for %s is unconfirmed (%s)\n' "${vm}" "${release_error}" >&2
      fi
      return 1
    fi
    runtime_release_confirmed=true
  fi
  canceled="$(ftctl_state_cancel_block_jobs "${vm}" 2>/dev/null || echo 0)"
  if ftctl_state_wait_block_jobs_released "${vm}"; then
    :
  else
    rc=$?
    if [[ "${force_cleanup}" == "1" ]]; then
      ftctl_state_unprotect_add_warning warnings "block_jobs_release_timeout"
    else
      return "${rc}"
    fi
  fi
  if ftctl_state_wait_qmp_destinations_released "${vm}"; then
    :
  else
    rc=$?
    if [[ "${force_cleanup}" == "1" ]]; then
      ftctl_state_unprotect_add_warning warnings "qmp_destinations_release_timeout"
    else
      return "${rc}"
    fi
  fi
  remote_nbd_required="false"
  [[ "${FTCTL_PROFILE_BACKEND_MODE:-}" == "remote-nbd" ]] && remote_nbd_required="true"
  if remote_nbd_released="$(ftctl_state_release_remote_nbd_exports "${vm}")"; then
    :
  else
    rc=$?
    if [[ "${force_cleanup}" == "1" ]]; then
      remote_nbd_released="false"
      ftctl_state_unprotect_add_warning warnings "remote_nbd_release_failed"
    else
      return "${rc}"
    fi
  fi
  if unmapped="$(ftctl_state_unmap_local_krbd_destinations "${vm}")"; then
    :
  else
    rc=$?
    if [[ "${force_cleanup}" == "1" ]]; then
      unmapped="0"
      ftctl_state_unprotect_add_warning warnings "rbd_unmap_failed"
    else
      return "${rc}"
    fi
  fi
  if [[ "${FTCTL_PROFILE_MODE:-}" == ft ]] && ! ftctl_xcolo_release_firewall "${vm}"; then
    if [[ "${force_cleanup}" != 1 ]]; then
      echo "ERROR: FT firewall release unconfirmed for ${vm}" >&2
      return 1
    fi
    ftctl_state_unprotect_add_warning warnings "xcolo_firewall_release_failed"
  fi
  if [[ "${runtime_release_confirmed}" == "true" ]]; then
    ftctl_state_capture_released_definition "${vm}" || true
    ftctl_state_write_cloud_ft_release_receipt "${vm}" "${receipt}" \
      "${remote_nbd_required}" "${remote_nbd_released}" || return 1
    ftctl_xcolo_overlay_gc_generation_event "${vm}" released || true
  fi
  ftctl_state_remove_runtime_files "${vm}" "${retain_profile}"
  result="ok"
  [[ -n "${warnings}" ]] && result="warn"
  [[ "${force_cleanup}" == "1" ]] && forced_json="true" || forced_json="false"
  warnings_json="$(ftctl_state_unprotect_warnings_json "${warnings}")"
  ftctl_state_unprotect_log_warnings "${vm}" "${warnings}"
  ftctl_log_event "state" "protection.unprotect" "${result}" "${vm}" "" "force_cleanup=${force_cleanup} block_jobs_cancelled=${canceled} rbd_unmapped=${unmapped} remote_nbd_required=${remote_nbd_required} remote_nbd_released=${remote_nbd_released}"

  if [[ "${json}" == "1" ]]; then
    printf '{"command":"unprotect","result":"%s","vm":"%s","forced":%s,"block_jobs_cancelled":%s,"rbd_unmapped":%s,"remote_nbd_required":%s,"remote_nbd_released":%s,"runtime_release_confirmed":%s,"warnings":%s}\n' \
      "${result}" \
      "$(ftctl__json_escape "${vm}")" \
      "${forced_json}" \
      "${canceled}" \
      "${unmapped}" \
      "${remote_nbd_required}" \
      "${remote_nbd_released}" \
      "${runtime_release_confirmed}" \
      "${warnings_json}"
  else
    printf '%s: protection runtime removed\n' "${vm}"
  fi
}

# Retire the passive replica and pivot the primary back to its ordinary disks
# without removing the profile required to re-protect it after host maintenance.
ftctl_state_planned_standby_maintenance() {
  local vm="${1-}"
  local result

  if [[ "${FTCTL_PROFILE_MODE:-}" != "ft" || "${FTCTL_PROFILE_PROVISIONING_BACKEND:-}" != "cloud-managed" ]]; then
    printf '%s\n' 'ERROR: planned standby maintenance requires Cloud-managed FT' >&2
    return 2
  fi
  if [[ "$(ftctl_state_get "${vm}" transport_state 2>/dev/null)" != "standby_maintenance" ]]; then
    if ! result="$(ftctl_state_unprotect_vm "${vm}" 1 0 1)"; then
      printf '%s\n' "${result}"
      return 1
    fi
    jq -e '.runtime_release_confirmed == true' <<< "${result}" >/dev/null || return 1
    ftctl_state_set "${vm}" "protection_state=degraded" "transport_state=standby_maintenance" "admin_state=paused"
  fi
  printf '{"command":"planned-standby-maintenance","result":"ok","runtime_release_confirmed":true}\n'
}

ftctl_state_get_elapsed_key_sec() {
  local vm="${1-}"
  local key="${2-}"
  local value
  value="$(ftctl_state_get "${vm}" "${key}" 2>/dev/null || true)"
  [[ -n "${value}" ]] || return 1
  ftctl_elapsed_since_iso "${value}"
}

ftctl_state_emit_json_fields() {
  local vm="${1-}"
  local path line first="1" key value fallback_error protection_state conversion_state transport_state recovery_required
  path="$(ftctl_state_path "${vm}")"
  fallback_error=""
  recovery_required="$(ftctl_state_get "${vm}" xcolo_runtime_recovery_required 2>/dev/null || true)"
  protection_state="$(grep -E '^protection_state=' "${path}" 2>/dev/null | tail -n1 | cut -d= -f2- || true)"
  conversion_state="$(grep -E '^conversion_state=' "${path}" 2>/dev/null | tail -n1 | cut -d= -f2- || true)"
  transport_state="$(grep -E '^transport_state=' "${path}" 2>/dev/null | tail -n1 | cut -d= -f2- || true)"
  if [[ "${protection_state}" == "error" ||
        "${conversion_state}" == "error" ||
        "${transport_state}" == "failed" ]]; then
    fallback_error="$(grep -E '^xcolo_last_runtime_error=' "${path}" 2>/dev/null | tail -n1 | cut -d= -f2- || true)"
  fi
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    key="${line%%=*}"
    value="${line#*=}"
    if [[ "${recovery_required}" == "false" && "${key}" == xcolo_observed_* ]]; then
      continue
    fi
    if [[ "${key}" == "last_error" && -z "${value}" && -n "${fallback_error}" ]]; then
      value="${fallback_error}"
    fi
    if [[ "${first}" == "1" ]]; then
      first="0"
    else
      printf ","
    fi
    printf '"%s":"%s"' \
      "$(ftctl__json_escape "${key}")" \
      "$(ftctl__json_escape "${value}")"
  done < "${path}"
}

ftctl_state_emit_json_one() {
  local vm="${1-}"
  local result="${2-ok}"
  local progress_path progress_json
  printf '{"command":"status","result":"%s"' "$(ftctl__json_escape "${result}")"
  if [[ -f "$(ftctl_state_path "${vm}")" ]]; then
    printf ","
    ftctl_state_emit_json_fields "${vm}"
    progress_path="$(ftctl_state_path "${vm}").blockcopy.progress"
    if [[ -f "${progress_path}" ]]; then
      progress_json="$(cat "${progress_path}" 2>/dev/null || true)"
      if [[ -n "${progress_json}" ]] && python3 -m json.tool "${progress_path}" >/dev/null 2>&1; then
        printf ',"sync_progress":%s' "${progress_json}"
      fi
    fi
  else
    printf ',"vm":"%s"' "$(ftctl__json_escape "${vm}")"
  fi
  printf '}\n'
}

ftctl_state_emit_json_file_or_null() {
  local path="${1-}"
  if [[ -f "${path}" ]] && python3 -m json.tool "${path}" >/dev/null 2>&1; then
    cat "${path}"
  else
    printf 'null'
  fi
}

ftctl_state_emit_snapshot_one() {
  local vm="${1-}"
  local limit="${2-}"
  local line first count
  printf '{"command":"snapshot","result":"ok","vm":"%s","status":' "$(ftctl__json_escape "${vm}")"
  ftctl_state_emit_json_one "${vm}" "$([[ -f "$(ftctl_state_path "${vm}")" ]] && echo ok || echo not_found)" | tr -d '\r\n'
  printf ',"check":'
  ftctl_state_emit_json_file_or_null "$(ftctl_state_check_path "${vm}")" | tr -d '\r\n'
  printf ',"health":'
  ftctl_state_emit_json_file_or_null "$(ftctl_state_health_path)" | tr -d '\r\n'
  printf ',"events":['
  first="1"
  count=0
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    if [[ "${first}" == "1" ]]; then
      first="0"
    else
      printf ','
    fi
    printf '%s' "${line}"
    count=$((count + 1))
  done < <(ftctl_events_collect_lines "${vm}" "${limit}")
  printf '],"event_count":%s}\n' "${count}"
}

ftctl_state_print_snapshot() {
  local vm="${1-}"
  local json="${2-0}"
  local limit="${3-}"
  local f name first count

  if [[ "${json}" != "1" ]]; then
    if [[ -n "${vm}" ]]; then
      ftctl_state_print_one "${vm}" "0"
      printf 'check_snapshot=%s health_snapshot=%s\n' "$(ftctl_state_check_path "${vm}")" "$(ftctl_state_health_path)"
    else
      ftctl_state_print_status "" "0"
      printf 'health_snapshot=%s\n' "$(ftctl_state_health_path)"
    fi
    return 0
  fi

  if [[ -n "${vm}" ]]; then
    ftctl_state_emit_snapshot_one "${vm}" "${limit}"
    return 0
  fi

  shopt -s nullglob
  first="1"
  count=0
  printf '{"command":"snapshot","result":"ok","items":['
  for f in "${FTCTL_STATE_DIR}"/*.state; do
    name="$(basename "${f}" .state)"
    if [[ "${first}" == "1" ]]; then
      first="0"
    else
      printf ','
    fi
    ftctl_state_emit_snapshot_one "${name}" "${limit}" | tr -d '\r\n'
    count=$((count + 1))
  done
  printf '],"count":%s}\n' "${count}"
  shopt -u nullglob
}

ftctl_state_needs_cloud_ft_recovery() {
  local vm="${1-}"
  ! ftctl_state_exists "${vm}" || [[ "$(ftctl_state_get "${vm}" xcolo_runtime_recovery_required 2>/dev/null || true)" == "true" ]]
}

ftctl_state_recover_cloud_ft() (
  local vm="${1-}" json="${2-0}" persist="${3-0}"
  local peer standby_xml previous_generation prefix uri domain rc out err domain_state role migration item
  local -a fields=()
  [[ -f "$(ftctl_profile_path "${vm}")" ]] || return 1
  ftctl_profile_load_vm "${vm}" || return 1
  [[ "${FTCTL_PROFILE_MODE}" == "ft" && "${FTCTL_PROFILE_PROVISIONING_BACKEND}" == "cloud-managed" ]] || return 1

  peer="${FTCTL_PROFILE_SECONDARY_VM_NAME}"
  standby_xml="$(ftctl_standby_generated_xml_path "${vm}")"
  # A newly saved profile can precede the first protection job. An older
  # generated XML for a different standby can also remain after re-registration.
  [[ -n "${peer}" && -f "${standby_xml}" ]] || return 1
  grep -Fq -- "<name>${peer}</name>" "${standby_xml}" || return 1
  previous_generation="$(grep -m1 -oE '/xcolo/protect-[[:alnum:]_.-]+/' "${standby_xml}" |
    sed -n '1s#^/xcolo/\([^/]*\)/$#\1#p' || true)"
  fields=(
    "vm=${vm}" "mode=ft" "profile=${FTCTL_PROFILE_NAME}"
    "provisioning_backend=cloud-managed" "provisioning_state=${FTCTL_PROFILE_PROVISIONING_STATE}"
    "primary_uri=${FTCTL_PROFILE_PRIMARY_URI}" "secondary_uri=${FTCTL_PROFILE_SECONDARY_URI}"
    "secondary_vm_name=${peer}" "protection_state=error" "transport_state=unknown"
    "active_side=unknown" "admin_state=active" "fencing_state=unknown"
    "last_error=xcolo_runtime_recovery_required" "xcolo_runtime_recovery_required=true"
    "xcolo_previous_overlay_generation=${previous_generation:-unknown}"
  )

  # A live QMP role cannot authorize resuming a previous boot's protection.
  for prefix in primary secondary; do
    if [[ "${prefix}" == "primary" ]]; then
      uri="${FTCTL_PROFILE_PRIMARY_URI}"
      domain="${vm}"
    else
      uri="${FTCTL_PROFILE_SECONDARY_URI}"
      domain="${peer}"
    fi
    out=""
    err=""
    rc=0
    domain_state="unreachable"
    role=""
    migration=""
    if [[ -n "${uri}" ]]; then
      ftctl_virsh 5 out err rc -- -c "${uri}" domstate "${domain}" || true
    fi
    if [[ "${rc}" == "0" && -n "${out}" ]]; then
      domain_state="${out%%$'\n'*}"
      case "${domain_state}" in
        running|paused)
          ftctl_xcolo_query_colo_mode "${uri}" "${domain}" role || true
          ftctl_xcolo_query_migrate_status "${uri}" "${domain}" migration || true
          ;;
      esac
    elif [[ -n "${uri}" ]]; then
      rc=0
      ftctl_virsh 5 out err rc -- -c "${uri}" list --all --name || true
      if [[ "${rc}" == "0" ]]; then
        if grep -Fxq -- "${domain}" <<< "${out}"; then
          domain_state="unknown"
        else
          domain_state="not-found"
        fi
      fi
    fi
    fields+=("xcolo_observed_${prefix}_domain_state=${domain_state}"
      "xcolo_observed_${prefix}_role=${role:-unknown}"
      "xcolo_observed_${prefix}_migration=${migration:-unknown}")
  done
  fields+=("xcolo_observed_at=$(ftctl_now_iso8601)")

  if [[ "${persist}" == "1" ]]; then
    ftctl_state_write_kv_all "$(ftctl_state_path "${vm}")" "${fields[@]}" || return 1
    ftctl_log_event "colo" "xcolo.recovery_required" "warn" "${vm}" "" "reason=missing_boot_runtime_state"
  fi
  if [[ "${json}" == "1" ]]; then
    printf '{"command":"status","result":"ok"'
    for item in "${fields[@]}"; do
      printf ',"%s":"%s"' "${item%%=*}" "$(ftctl__json_escape "${item#*=}")"
    done
    printf '}\n'
  else
    printf '%s mode=ft state=error transport=unknown active=unknown last_error=xcolo_runtime_recovery_required\n' "${vm}"
  fi
)

ftctl_state_print_one() {
  local vm="${1-}"
  local json="${2-0}"
  local refresh_recovery="${3-1}" path
  path="$(ftctl_state_path "${vm}")"
  if [[ "${refresh_recovery}" == "1" ]] && ftctl_state_needs_cloud_ft_recovery "${vm}" && ftctl_state_recover_cloud_ft "${vm}" "${json}"; then
    return 0
  fi
  [[ -f "${path}" ]] || {
    if [[ "${json}" == "1" ]]; then
      ftctl_state_emit_json_one "${vm}" "not_found"
    else
      printf '%s: state not found\n' "${vm}"
    fi
    return 1
  }
  if [[ "${json}" == "1" ]]; then
    ftctl_state_emit_json_one "${vm}" "ok"
  else
    printf '%s mode=%s state=%s transport=%s active=%s admin=%s rearm_count=%s failover_count=%s\n' \
      "${vm}" \
      "$(ftctl_state_get "${vm}" "mode" || true)" \
      "$(ftctl_state_get "${vm}" "protection_state" || true)" \
      "$(ftctl_state_get "${vm}" "transport_state" || true)" \
      "$(ftctl_state_get "${vm}" "active_side" || true)" \
      "$(ftctl_state_get "${vm}" "admin_state" || true)" \
      "$(ftctl_state_get "${vm}" "rearm_count" || true)" \
      "$(ftctl_state_get "${vm}" "failover_count" || true)"
  fi
}

ftctl_state_print_status() {
  local vm="${1-}"
  local json="${2-0}"
  local f name first count
  if [[ -n "${vm}" ]]; then
    ftctl_state_print_one "${vm}" "${json}"
    return $?
  fi
  shopt -s nullglob
  if [[ "${json}" == "1" ]]; then
    first="1"
    count=0
    printf '{"command":"status","result":"ok","items":['
    for f in "${FTCTL_STATE_DIR}"/*.state; do
      name="$(basename "${f}" .state)"
      count=$((count + 1))
      if [[ "${first}" == "1" ]]; then
        first="0"
      else
        printf ','
      fi
      ftctl_state_emit_json_one "${name}" "ok" | tr -d '\r\n'
    done
    printf '],"count":%s}\n' "${count}"
    shopt -u nullglob
    return 0
  fi
  for f in "${FTCTL_STATE_DIR}"/*.state; do
    name="$(basename "${f}" .state)"
    ftctl_state_print_one "${name}" "0"
  done
  shopt -u nullglob
}
