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

# Load the Prism request helpers only in the Nutanix cycle subprocess.
ftctl_dr_nutanix_load_library() {
  local library="${FTCTL_LIB_BASE}/n2k"
  [[ -r "${library}/nutanix_api.sh" && -r "${library}/source_adapter.sh" ]] || return 130
  # shellcheck source=/dev/null
  source "${library}/nutanix_api.sh"
  # shellcheck source=/dev/null
  source "${library}/source_adapter.sh"
}

ftctl_dr_nutanix_endpoint_host() {
  local endpoint="${1-}" pattern
  pattern='^https://(\[[0-9A-Fa-f:]+\]|[A-Za-z0-9.-]+):([0-9]{1,5})/?$'
  [[ "${endpoint}" =~ $pattern ]] || return 130
  local port="${BASH_REMATCH[2]}"
  (( 10#$port > 0 && 10#$port <= 65535 )) || return 130
  printf '%s\n' "${BASH_REMATCH[1]}"
}

ftctl_dr_nutanix_request() {
  local method="$1" path="$2" result_var="$3" status_var="$4" prism_response="" prism_status="" prism_error=""
  n2k_nutanix_api_request_capture "${method}" "${prism_element}" "${path}" \
    "${prism_user}" "${prism_password}" "${prism_insecure}" "" prism_response prism_status prism_error || true
  printf -v "${result_var}" '%s' "${prism_response}"
  printf -v "${status_var}" '%s' "${prism_status}"
}

ftctl_dr_nutanix_snapshot_matches() {
  local descriptor="$1" snapshot_id="$2" snapshot_name="$3" vm="$4"
  jq -e --arg id "${snapshot_id}" --arg name "${snapshot_name}" --arg vm "${vm}" '
    .metadata.uuid == $id and (.status.name // .spec.name) == $name
    and (.status.resources.entity_uuid // .spec.resources.entity_uuid) == $vm
  ' <<< "${descriptor}" >/dev/null
}

ftctl_dr_nutanix_snapshot_delete() {
  local receipt="$1" descriptor="" status="" id name vm
  [[ -s "${receipt}" ]] || return 0
  IFS=$'\t' read -r id name vm < <(jq -r '[.uuid,.name,.vm] | @tsv' "${receipt}") || return 1
  [[ "${id}" =~ $prism_uuid && "${vm}" == "${prism_vm}" && "${name}" == "${owned_name}" ]] || return 1
  ftctl_dr_nutanix_request GET "/api/nutanix/v3/vm_snapshots/${id}" descriptor status
  if [[ "${status}" != 404 ]]; then
    [[ "${status}" == 200 ]] && ftctl_dr_nutanix_snapshot_matches "${descriptor}" "${id}" "${name}" "${vm}" || return 1
    ftctl_dr_nutanix_request DELETE "/api/nutanix/v3/vm_snapshots/${id}" descriptor status
    [[ "${status}" == 200 || "${status}" == 202 || "${status}" == 204 || "${status}" == 404 ]] || return 1
  fi
  local count
  for ((count=0; count<20; count++)); do
    ftctl_dr_nutanix_request GET "/api/nutanix/v3/vm_snapshots/${id}" descriptor status
    if [[ "${status}" == 404 ]]; then
      rm -f -- "${receipt}"
      return 0
    fi
    sleep 1
  done
  return 1
}

ftctl_dr_nutanix_snapshot_create() {
  local receipt="$1" descriptor_path="$2" response id status="" descriptor="" source_at
  if [[ -s "${receipt}" ]]; then
    id="$(jq -er '.uuid' "${receipt}")" || return 132
    [[ "${id}" =~ $prism_uuid ]] || return 132
  else
    response="$(n2k_source_v3_create_vm_snapshot "${prism_element}" "${prism_user}" "${prism_password}" \
      "${prism_insecure}" "${prism_vm}" "${owned_name}" 14400 2>/dev/null)" || return 131
    id="$(jq -er '.metadata.uuid' <<< "${response}")" || return 131
    [[ "${id}" =~ $prism_uuid ]] || return 131
    source_at="$(ftctl_now_iso8601)"
    jq -n --arg id "${id}" --arg name "${owned_name}" --arg vm "${prism_vm}" --arg at "${source_at}" \
      '{uuid:$id,name:$name,vm:$vm,capturedAt:$at}' > "${receipt}.tmp" || return 132
    mv -- "${receipt}.tmp" "${receipt}" || return 132
  fi
  local count
  for ((count=0; count<90; count++)); do
    ftctl_dr_scheduler_write_fence "${plan}" || return $?
    ftctl_dr_nutanix_request GET "/api/nutanix/v3/vm_snapshots/${id}" descriptor status
    [[ "${status}" == 200 ]] || return 131
    ftctl_dr_nutanix_snapshot_matches "${descriptor}" "${id}" "${owned_name}" "${prism_vm}" || return 132
    case "$(jq -r '.status.state' <<< "${descriptor}")" in
      COMPLETE)
        printf '%s\n' "${descriptor}" > "${descriptor_path}"
        return $?
        ;;
      ERROR|FAILED|FAILURE) return 131 ;;
    esac
    sleep 2
  done
  return 131
}

ftctl_dr_nutanix_mount_source() {
  local snapshot="$1" mount_root="$2" container path mount_path
  local path_pattern='^/([A-Za-z0-9_-]+)/[.]snapshot/([A-Za-z0-9_.-]+/)+[.]acropolis/vmdisk/[0-9a-f-]{36}$'
  [[ "${snapshot}" =~ $path_pattern && "${snapshot}" != *'/../'* && "${snapshot}" != *'/./'* ]] || return 132
  container="${BASH_REMATCH[1]}"
  mount_path="${mount_root}/${container}"
  if ! mountpoint -q "${mount_path}"; then
    mkdir -p -- "${mount_path}" || return 132
    timeout 30 mount -t nfs -o ro,vers=3,proto=tcp,nolock,nosuid,nodev,noexec,timeo=50,retrans=3 \
      "${prism_nfs_host}:/${container}" "${mount_path}" >&2 || return 133
  fi
  findmnt -n -o OPTIONS --mountpoint "${mount_path}" | grep -Eq '(^|,)ro(,|$)' || return 133
  path="${mount_root}${snapshot}"
  [[ "$(realpath -e -- "${path}")" == "${path}" && -f "${path}" && -r "${path}" ]] || return 133
  printf '%s\n' "${path}"
}

ftctl_dr_nutanix_unmount_sources() {
  local mount_root="$1" dir rc=0
  for dir in "${mount_root}"/*; do
    [[ -d "${dir}" && ! -L "${dir}" ]] || continue
    if mountpoint -q "${dir}"; then
      timeout 20 umount --recursive -- "${dir}" || rc=1
    fi
    rmdir -- "${dir}" || rc=1
  done
  return "${rc}"
}

ftctl_dr_nutanix_profile_matches() {
  [[ "$(ftctl_dr_runtime_profile_value "$1" source.provider)" == "NUTANIX" &&
     "$(ftctl_dr_runtime_profile_value "$1" target.provider)" == "ABLESTACK" ]]
}

ftctl_dr_nutanix_seed_paths() {
  local mapping="$1" inventory="$2" descriptor="$3" output="$4"
  python3 "${FTCTL_LIB_BASE}/ftctl/dr_nutanix_snapshot.py" "${mapping}" "${inventory}" "${descriptor}" > "${output}"
}

ftctl_dr_nutanix_run_copy() {
  local plan="$1" run="$2" disk="$3" source="$4" size="$5"
  local device target_path target_uri target_format target_type owner output errors result=0
  device="$(jq -er '.device' <<< "$disk")" || return 132
  target_path="$(jq -er '.targetPath' <<< "$disk")" || return 132
  target_format="$(jq -er '.targetFormat' <<< "$disk")" || return 132
  target_type="$(jq -er '.targetType' <<< "$disk")" || return 132
  if [[ "$(stat -c %s -- "${source}")" != "$size" ]]; then
    return 132
  fi
  ftctl_dr_ablestack_target_uri_for_qemu "${target_path}" target_uri
  owner="$(ftctl_dr_ablestack_export_persist_dir "${plan}")"
  ftctl_dr_scheduler_write_fence "${plan}" || return $?
  ftctl_dr_ablestack_backing_receipt "${owner}" LOCAL "${device}" "${target_uri}" check >/dev/null || return $?
  ftctl_dr_ablestack_prepare_target "${target_path}" "${target_format}" "${size}" "${target_type}" || return 134
  ftctl_dr_ablestack_backing_receipt "${owner}" LOCAL "${device}" "${target_uri}" claim >/dev/null || return $?
  ftctl_dr_scheduler_write_fence "${plan}" || return $?
  ftctl_cmd_run "${FTCTL_DR_FULL_SEED_TIMEOUT_SEC:-3600}" output errors result -- \
    qemu-img convert -n -S 0 -f raw -O "${target_format}" "${source}" "${target_uri}" || true
  [[ "${result}" == 0 ]] || return 134
  ftctl_dr_scheduler_write_fence "${plan}" || return $?
  ftctl_cmd_run "${FTCTL_DR_FULL_SEED_TIMEOUT_SEC:-3600}" output errors result -- \
    qemu-img compare -q -f raw -F "${target_format}" "${source}" "${target_uri}" || true
  [[ "${result}" == 0 ]] || return 134
  ftctl_log_event dr-runtime dr.nutanix.seed_disk ok "" "" \
    "plan=${plan} run=${run} device=${device} bytes=${size}"
}

ftctl_dr_nutanix_data_plane_available() {
  local library="${FTCTL_LIB_BASE:-${BASH_SOURCE[0]%/*}/..}/n2k"
  [[ -r "${library}/nutanix_api.sh" && -r "${library}/source_adapter.sh" ]] &&
    command -v qemu-img mount.nfs findmnt jq python3 >/dev/null
}

ftctl_dr_nutanix_preflight_code() {
  local profile="$1" endpoint reference
  if ! ftctl_dr_nutanix_profile_matches "${profile}" || ! ftctl_dr_checkpoint_enabled "${profile}"; then
    printf 'DR_NUTANIX_PROFILE_INVALID\n'
    return 1
  fi
  endpoint="$(ftctl_dr_runtime_profile_value "${profile}" source.endpoint)"
  reference="$(ftctl_dr_runtime_profile_value "${profile}" source.externalRef)"
  if ! ftctl_dr_nutanix_endpoint_host "${endpoint}" >/dev/null ||
      [[ ! "${reference}" =~ ^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$ ]]; then
    printf 'DR_NUTANIX_SOURCE_IDENTITY_INVALID\n'
    return 1
  fi
  if ! ftctl_dr_nutanix_data_plane_available; then
    printf 'DR_NUTANIX_DATA_PLANE_UNAVAILABLE\n'
    return 1
  fi
  return 0
}

ftctl_dr_nutanix_cleanup_cycle() {
  local mount_root="$1" receipt="$2"
  if ! ftctl_dr_nutanix_unmount_sources "${mount_root}" >/dev/null 2>&1; then
    ftctl_log_event dr-runtime dr.nutanix.cleanup warn "" "" "plan=${plan} run=${run} reason=mount_cleanup_failed"
  fi
  if ! ftctl_dr_nutanix_snapshot_delete "${receipt}"; then
    ftctl_log_event dr-runtime dr.nutanix.cleanup warn "" "" "plan=${plan} run=${run} reason=snapshot_cleanup_pending"
  fi
}

ftctl_dr_nutanix_load_context() {
  local plan="$1" profile="$2"
  local credentials
  credentials="$(ftctl_dr_runtime_credential_path "${plan}")"
  [[ -f "${credentials}" && ! -L "${credentials}" ]] || return 131
  prism_element="$(ftctl_dr_runtime_profile_value "${profile}" source.endpoint)"
  prism_vm="$(ftctl_dr_runtime_profile_value "${profile}" source.externalRef)"
  prism_nfs_host="$(ftctl_dr_nutanix_endpoint_host "${prism_element}")" || return 130
  prism_user="$(jq -er '.credentials.source | select(.type == "PRISM") | .principal | select(type=="string" and length>0)' "${credentials}")" || return 131
  prism_password="$(jq -er '.credentials.source.auth.password | select(type=="string" and length>0)' "${credentials}")" || return 131
  prism_insecure="$(jq -r 'if .credentials.source.tlsVerify == false then 1 else 0 end' "${credentials}")"
}

ftctl_dr_nutanix_cycle_name() {
  local plan="$1" run="$2" sequence="$3"
  printf 'mold-dr-%s\n' "$(printf '%s:%s:%s' "${plan}" "${run}" "${sequence}" | sha256sum | cut -c1-40)"
}

ftctl_dr_nutanix_cleanup_canceled() (
  local plan="$1" run="$2" profile="$3" root directory suffix owned_name
  local prism_element prism_nfs_host prism_vm prism_user prism_password prism_insecure
  local prism_uuid='^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
  local N2K_NUTANIX_CONNECT_TIMEOUT=5 N2K_NUTANIX_MAX_TIME=8
  [[ "${run}" =~ $prism_uuid ]] || return 2
  root="$(dirname "$(ftctl_dr_checkpoint_pending_path "${plan}")")/nutanix"
  for directory in "${root}/${run}-"*; do
    [[ -d "${directory}" && ! -L "${directory}" ]] || continue
    suffix="${directory##*-}"
    [[ "${suffix}" =~ ^[1-9][0-9]*$ ]] || continue
    if [[ -d "${directory}/mount" && ! -L "${directory}/mount" ]]; then
      ftctl_dr_nutanix_unmount_sources "${directory}/mount" || return 133
    fi
    if [[ -s "${directory}/snapshot-receipt.json" ]]; then
      ftctl_dr_nutanix_load_library || return $?
      ftctl_dr_nutanix_load_context "${plan}" "${profile}" || return $?
      owned_name="$(ftctl_dr_nutanix_cycle_name "${plan}" "${run}" "${suffix}")"
      ftctl_dr_nutanix_snapshot_delete "${directory}/snapshot-receipt.json" || return 131
    fi
  done
)

ftctl_dr_nutanix_replication_cycle() (
  local plan="$1" run="$2" profile="$3" sequence="$4" cycle_type="$5"
  local prism_element prism_nfs_host prism_vm prism_user prism_password prism_insecure
  local prism_uuid='^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
  local owned_name work receipt mount_root disk_map mapped source_disk inventory="" status="" mapping row bytes
  local started source_at target_at rpo virtual_bytes=0 requested_mode=FULL_SEED manifest checkpoint
  [[ "${cycle_type}" == full-seed || "${cycle_type}" == full-reseed ]] || return 135
  [[ "${sequence}" =~ ^[1-9][0-9]*$ ]] || return 132
  ftctl_dr_nutanix_preflight_code "${profile}" >/dev/null || return 130
  ftctl_dr_nutanix_load_library || return $?
  ftctl_dr_nutanix_load_context "${plan}" "${profile}" || return $?

  # The run directory is private. It contains API metadata, a recoverable ownership receipt and transient mountpoints.
  umask 077
  local N2K_NUTANIX_CONNECT_TIMEOUT=8 N2K_NUTANIX_MAX_TIME=20
  work="$(dirname "$(ftctl_dr_checkpoint_pending_path "${plan}")")/nutanix/$(ftctl_dr_runtime_key "${run}")-${sequence}"
  ftctl_ensure_dir "${work}" 0700
  mount_root="${work}/mount"
  ftctl_ensure_dir "${mount_root}" 0700
  receipt="${work}/snapshot-receipt.json"
  owned_name="$(ftctl_dr_nutanix_cycle_name "${plan}" "${run}" "${sequence}")"
  disk_map="$(ftctl_dr_ablestack_disk_map_path "${plan}")"
  ftctl_dr_ablestack_canonicalize_profile "${profile}" "${disk_map}" || return 132
  if jq -e '(.transport.exports // []) | length > 0' "${disk_map}" >/dev/null; then
    # A source worker must also be connected to the local target storage for this transport.
    return 132
  fi

  ftctl_dr_nutanix_request GET "/PrismGateway/services/rest/v2.0/vms/${prism_vm}?include_vm_disk_config=true" inventory status
  [[ "${status}" == 200 && "$(jq -r '.uuid' <<< "${inventory}")" == "${prism_vm}" ]] || return 131
  printf '%s\n' "${inventory}" > "${work}/inventory.json"
  trap 'ftctl_dr_nutanix_cleanup_cycle "${mount_root}" "${receipt}"' EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  ftctl_dr_scheduler_write_fence "${plan}" || return $?
  ftctl_dr_nutanix_snapshot_create "${receipt}" "${work}/snapshot.json" || return $?
  source_at="$(jq -er '.capturedAt' "${receipt}")" || return 132
  mapped="${work}/sources.json"
  ftctl_dr_nutanix_seed_paths "${disk_map}" "${work}/inventory.json" "${work}/snapshot.json" "${mapped}" || return $?

  while IFS= read -r row; do
    source_disk="$(ftctl_dr_nutanix_mount_source "$(jq -er '.source' <<< "${row}")" "${mount_root}")" || return $?
    mapping="$(jq -ec '.mapping' <<< "${row}")" || return 132
    bytes="$(jq -er '.size' <<< "${row}")" || return 132
    ftctl_dr_nutanix_run_copy "${plan}" "${run}" "${mapping}" "${source_disk}" "${bytes}" || return $?
    virtual_bytes=$((virtual_bytes + bytes))
  done < <(jq -c '.[]' "${mapped}")
  [[ "${virtual_bytes}" -gt 0 ]] || return 132
  ftctl_dr_scheduler_write_fence "${plan}" || return $?
  target_at="$(ftctl_now_iso8601)"
  started="$(ftctl_iso_to_epoch "${source_at}")"
  rpo=$(( $(ftctl_iso_to_epoch "${target_at}") - started ))
  if [[ "${cycle_type}" == full-reseed ]]; then requested_mode=FULL_RESEED; fi
  manifest="$(ftctl_dr_ablestack_manifest_path "${plan}" "${run}-${sequence}")"
  checkpoint="$(ftctl_dr_ablestack_checkpoint_path "${plan}" "${run}-${sequence}")"
  FTCTL_DR_PRODUCER_RUN_UUID="${run}" ftctl_dr_ablestack_write_manifest \
    "${disk_map}" "${work}/unused.jsonl" "${manifest}" "nutanix-${cycle_type}-complete" || return $?
  FTCTL_DR_PRODUCER_RUN_UUID="${run}" ftctl_dr_ablestack_write_checkpoint \
    "${disk_map}" "${manifest}" "${checkpoint}" TARGET_READY "${source_at}" "${target_at}" "${rpo}" \
    "${requested_mode}" "${requested_mode}" false "" "" "${sequence}" 0 0 || return $?
  printf '%s\t%s\n' "${manifest}" "${checkpoint}"
)
