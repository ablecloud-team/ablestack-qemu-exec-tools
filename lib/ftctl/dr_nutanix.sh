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
  local method="$1" path="$2" result_var="$3" status_var="$4" request_body="${5-}"
  local prism_response="" prism_status="" prism_error=""
  n2k_nutanix_api_request_capture "${method}" "${prism_element}" "${path}" \
    "${prism_user}" "${prism_password}" "${prism_insecure}" "${request_body}" prism_response prism_status prism_error || true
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

ftctl_dr_nutanix_prepare_target() {
  local disk="$1" size="$2"
  local device target_path target_uri target_format target_type owner
  device="$(jq -er '.device' <<< "$disk")" || return 132
  target_path="$(jq -er '.targetPath' <<< "$disk")" || return 132
  target_format="$(jq -er '.targetFormat' <<< "$disk")" || return 132
  target_type="$(jq -er '.targetType' <<< "$disk")" || return 132
  ftctl_dr_ablestack_target_uri_for_qemu "${target_path}" target_uri
  owner="$(ftctl_dr_ablestack_export_persist_dir "${plan}")"
  ftctl_dr_scheduler_write_fence "${plan}" || return $?
  ftctl_dr_ablestack_backing_receipt "${owner}" LOCAL "${device}" "${target_uri}" check >/dev/null || return $?
  ftctl_dr_ablestack_prepare_target "${target_path}" "${target_format}" "${size}" "${target_type}" || return 134
  ftctl_dr_ablestack_backing_receipt "${owner}" LOCAL "${device}" "${target_uri}" claim >/dev/null || return $?
  printf '%s\n' "${target_uri}"
}

ftctl_dr_nutanix_baseline() {
  local operation="$1"
  shift
  python3 "${FTCTL_LIB_BASE}/ftctl/dr_nutanix_baseline.py" "${operation}" "${plan}" "${run}" "${sequence}" "${disk_map}" "$@"
}

ftctl_dr_nutanix_baseline_snapshot() {
  local baseline="$1" output="$2" id name vm descriptor="" status=""
  IFS=$'\t' read -r id name vm < <(jq -r '[.snapshot.uuid,.snapshot.name,.snapshot.vm] | @tsv' <<< "$baseline")
  [[ "${id}" =~ $prism_uuid && "${vm}" == "${prism_vm}" ]] || return 132
  ftctl_dr_nutanix_request GET "/api/nutanix/v3/vm_snapshots/${id}" descriptor status
  [[ "${status}" != 404 ]] || return 41
  [[ "${status}" == 200 ]] || return 131
  ftctl_dr_nutanix_snapshot_matches "${descriptor}" "${id}" "${name}" "${vm}" || return 132
  jq -e '.status.state == "COMPLETE"' <<< "$descriptor" >/dev/null || return 131
  printf '%s\n' "${descriptor}" > "$output"
}

ftctl_dr_nutanix_changed_regions() {
  local row="$1" baseline_map="$2"
  local disk path reference size response="" status="" cursor=0 next state body page extents='[]'
  disk="$(jq -er '.mapping.sourcePath' <<< "$row")" || return 132
  path="$(jq -er '.source' <<< "$row")" || return 132
  size="$(jq -er '.size' <<< "$row")" || return 132
  reference="$(jq -er --arg id "$disk" '.[] | select(.mapping.sourcePath == $id) | .source' "$baseline_map")" || return 132
  [[ "$path" != "$reference" ]] || return 132
  local index
  for ((index=0; index<256; index++)); do
    body="$(n2k_source_legacy_changed_regions_body "$path" "$reference" "$cursor")" || return 136
    ftctl_dr_nutanix_request POST "/api/nutanix/v3/data/changed_regions" response status "$body"
    [[ "${status}" == 200 ]] || return 136
    page="$(jq -ec --argjson size "$size" '
      select(type == "object" and ((.file_size // $size) == $size))
      | (.region_list // .regions // .changed_regions) | select(type == "array")
      | map({offset,length,type:(.type | ascii_downcase)})
    ' <<< "$response")" || return 136
    extents="$(jq -cn --argjson a "$extents" --argjson b "$page" '$a + $b')" || return 136
    next="$(jq -r '.next_offset // empty' <<< "$response")" || return 136
    state="$(n2k_source_changed_regions_next_offset_state "$cursor" "$next")" || return 136
    if [[ "${state}" == complete ]]; then
      printf '%s\n' "$extents"
      return 0
    fi
    cursor="${state#next:}"
  done
  return 136
}

ftctl_dr_nutanix_data_plane_available() {
  local library="${FTCTL_LIB_BASE:-${BASH_SOURCE[0]%/*}/..}/n2k"
  [[ -r "${library}/nutanix_api.sh" && -r "${library}/source_adapter.sh" ]] &&
    command -v qemu-img qemu-io mount.nfs findmnt jq python3 >/dev/null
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
  local mount_root="$1" receipt="$2" retain_snapshot="$3"
  if ! ftctl_dr_nutanix_unmount_sources "${mount_root}" >/dev/null 2>&1; then
    ftctl_log_event dr-runtime dr.nutanix.cleanup warn "" "" "plan=${plan} run=${run} reason=mount_cleanup_failed"
  fi
  if [[ "${retain_snapshot}" != true ]] && ! ftctl_dr_nutanix_snapshot_delete "${receipt}"; then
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
  local plan="$1" run="$2" profile="$3" root directory suffix owned_name sequence disk_map receipt_id decision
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
      sequence="${suffix}"
      disk_map="$(ftctl_dr_ablestack_disk_map_path "${plan}")"
      receipt_id="$(jq -er '.uuid' "${directory}/snapshot-receipt.json")" || return 132
      if [[ -f "${directory}/baseline.json" ]]; then
        decision="$(ftctl_dr_nutanix_baseline cancel "${receipt_id}")" || return $?
        [[ "${decision}" != retain ]] || continue
      fi
      ftctl_dr_nutanix_snapshot_delete "${directory}/snapshot-receipt.json" || return 131
    fi
  done
)

ftctl_dr_nutanix_replication_cycle() (
  local plan="$1" run="$2" profile="$3" sequence="$4" cycle_type="$5"
  local prism_element prism_nfs_host prism_vm prism_user prism_password prism_insecure
  local prism_uuid='^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
  local owned_name work receipt mount_root disk_map mapped source_disk inventory="" status="" row bytes target
  local started source_at target_at rpo virtual_bytes=0 requested_mode=FULL_SEED effective_mode=FULL_SEED manifest checkpoint
  local state baseline baseline_identity target_identity current_id previous_id rc=0 extents rows changed_bytes="" extent_count=0
  local reason="" verified=false retain_snapshot=false mode=full
  [[ "${cycle_type}" == full-seed || "${cycle_type}" == full-reseed || "${cycle_type}" == incremental || "${cycle_type}" == failover-final ]] || return 135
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
  trap 'ftctl_dr_nutanix_cleanup_cycle "${mount_root}" "${receipt}" "${retain_snapshot}"' EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  ftctl_dr_scheduler_write_fence "${plan}" || return $?
  ftctl_dr_nutanix_snapshot_create "${receipt}" "${work}/snapshot.json" || return $?
  source_at="$(jq -er '.capturedAt' "${receipt}")" || return 132
  mapped="${work}/sources.json"
  ftctl_dr_nutanix_seed_paths "${disk_map}" "${work}/inventory.json" "${work}/snapshot.json" "${mapped}" || return $?

  # Prepare and validate the entire target set before reading the shared marker.
  rows="${work}/rows.jsonl"
  : > "$rows"
  while IFS= read -r row; do
    bytes="$(jq -er '.size' <<< "${row}")" || return 132
    target="$(ftctl_dr_nutanix_prepare_target "$(jq -ec '.mapping' <<< "${row}")" "${bytes}")" || return $?
    jq -c --arg target "$target" '. + {target:$target}' <<< "$row" >> "$rows" || return 132
    virtual_bytes=$((virtual_bytes + bytes))
  done < <(jq -c '.[]' "${mapped}")
  [[ "${virtual_bytes}" -gt 0 ]] || return 132
  state="$(ftctl_dr_nutanix_baseline get)" || return $?
  baseline="$(jq -c '.baseline // {}' <<< "$state")" || return 132
  baseline_identity="$(jq -r '.baselineIdentity // empty' <<< "$state")" || return 132
  target_identity="$(jq -er '.targetIdentity' <<< "$state")" || return 132
  current_id="$(jq -er '.uuid' "$receipt")" || return 132

  case "${cycle_type}" in
    full-reseed) requested_mode=FULL_RESEED; effective_mode=FULL_RESEED ;;
    incremental|failover-final)
      requested_mode=CBT_INCREMENTAL
      effective_mode=FULL_RESEED
      if jq -e '.pending != null' <<< "$state" >/dev/null; then
        reason=NUTANIX_PREVIOUS_WRITE_INCOMPLETE
      elif [[ -z "${baseline_identity}" ]]; then
        reason=NUTANIX_BASELINE_MISSING
      elif [[ "$(jq -r '.targetIdentity // empty' <<< "$baseline")" != "$target_identity" ]]; then
        reason=NUTANIX_TARGET_DISK_SET_CHANGED
      else
        ftctl_dr_nutanix_baseline_snapshot "${baseline}" "${work}/previous.json" || rc=$?
        case "${rc}" in
          0)
            ftctl_dr_nutanix_seed_paths "${disk_map}" "${work}/inventory.json" "${work}/previous.json" "${work}/previous-sources.json" || return $?
            previous_id="$(jq -er '.snapshot.uuid' <<< "$baseline")" || return 132
            [[ "${current_id}" != "${previous_id}" ]] || return 132
            mode=incremental
            effective_mode=CBT_INCREMENTAL
            ;;
          41) reason=NUTANIX_SOURCE_SNAPSHOT_MISSING ;;
          *) return "${rc}" ;;
        esac
      fi
      ;;
  esac

  local transfers="${work}/transfers.jsonl"
  : > "$transfers"
  while IFS= read -r row; do
    extents='[]'
    if [[ "${mode}" == incremental ]]; then
      extents="$(ftctl_dr_nutanix_changed_regions "$row" "${work}/previous-sources.json")" || return $?
      extent_count=$((extent_count + $(jq -r 'length' <<< "$extents")))
    fi
    source_disk="$(ftctl_dr_nutanix_mount_source "$(jq -er '.source' <<< "${row}")" "${mount_root}")" || return $?
    jq -c --arg src "$source_disk" --argjson extents "$extents" \
      '{source:$src,size,target,format:.mapping.targetFormat,device:.mapping.device,extents:$extents}' <<< "$row" >> "$transfers" || return 132
  done < "$rows"
  jq -s . "$transfers" > "${work}/transfers.json" || return 132
  if [[ "${mode}" == incremental ]]; then
    # A deleted reference has returned successful empty ranges on AOS.
    # Confirm the same immutable descriptor after the last range query.
    ftctl_dr_nutanix_baseline_snapshot "$baseline" "${work}/previous-verified.json" || return 136
    jq -Se '.status.snapshot_file_list | sort_by(.file_path)' "${work}/previous.json" > "${work}/before-files.json" || return 136
    jq -Se '.status.snapshot_file_list | sort_by(.file_path)' "${work}/previous-verified.json" > "${work}/after-files.json" || return 136
    cmp -s "${work}/before-files.json" "${work}/after-files.json" || return 136
  fi
  jq -n --slurpfile snap "$receipt" --arg run "${run}" --arg plan "${plan}" --argjson sequence "${sequence}" \
      --argjson previous "$baseline" --arg target "$target_identity" \
      '{checkpointRef:("ftctl:"+$plan+":"+$run+":"+($sequence|tostring)),run:$run,sequence:$sequence,snapshot:$snap[0],targetIdentity:$target} +
       (if $previous.snapshot then {previous:{snapshot:$previous.snapshot,run:$previous.run,sequence:$previous.sequence}} else {} end)' \
      > "${work}/baseline.json" || return 132
  ftctl_dr_scheduler_write_fence "${plan}" || return $?
  changed_bytes="$(ftctl_dr_nutanix_baseline apply "${work}/baseline.json" "${baseline_identity}" "${work}/transfers.json" \
    "${mode}" "${work}" "${FTCTL_DR_FULL_SEED_TIMEOUT_SEC:-3600}")" || return $?
  ftctl_dr_scheduler_write_fence "${plan}" || return $?
  if [[ "${mode}" == incremental ]]; then
    verified=true
    [[ "${changed_bytes}" != 0 ]] || effective_mode=NO_CHANGE
  else
    changed_bytes=""
  fi
  target_at="$(ftctl_now_iso8601)"
  started="$(ftctl_iso_to_epoch "${source_at}")"
  rpo=$(( $(ftctl_iso_to_epoch "${target_at}") - started ))
  manifest="$(ftctl_dr_ablestack_manifest_path "${plan}" "${run}-${sequence}")"
  checkpoint="$(ftctl_dr_ablestack_checkpoint_path "${plan}" "${run}-${sequence}")"
  FTCTL_DR_PRODUCER_RUN_UUID="${run}" ftctl_dr_ablestack_write_manifest \
    "${disk_map}" "${work}/unused.jsonl" "${manifest}" "nutanix-${cycle_type}-complete" || return $?
  FTCTL_DR_PRODUCER_RUN_UUID="${run}" ftctl_dr_ablestack_write_checkpoint \
    "${disk_map}" "${manifest}" "${checkpoint}" TARGET_READY "${source_at}" "${target_at}" "${rpo}" \
    "${requested_mode}" "${effective_mode}" "${verified}" "${changed_bytes}" "${reason}" "${sequence}" 0 0 || return $?
  jq --slurpfile baseline "${work}/baseline.json" --argjson v "${virtual_bytes}" --argjson extents "${extent_count}" \
    'del(.nbdTeardownStartedAtEpochMs,.nbdTeardownCompletedAtEpochMs,.nbdTeardownDurationMs)
     | . + {nutanixBaseline:$baseline[0],virtualBytes:$v,changedExtentCount:$extents,nbdTeardownState:"NOT_USED"}
     | .cycleMetrics = {planUuid,runUuid,sequence,cycleUuid,cycleToken,requestedMode,effectiveMode,reseedReason,
         incrementalVerified,metricsEstimated,baselineGeneration,cycleCommitState,virtualBytes,changedBytes,
         sourceReadBytes,targetWrittenBytes,transferPayloadBytes,changedExtentCount,nbdTeardownState,
         nbdSourceDeviceCount,nbdTargetDeviceCount,nbdQuarantinedDeviceCount}' \
    "${checkpoint}" > "${checkpoint}.tmp" && mv -- "${checkpoint}.tmp" "${checkpoint}" || return 134
  retain_snapshot=true
  ftctl_log_event dr-runtime dr.nutanix.cycle ok "" "" \
    "plan=${plan} run=${run} sequence=${sequence} mode=${effective_mode} bytes=${changed_bytes} extents=${extent_count} reason=${reason}"
  printf '%s\t%s\n' "${manifest}" "${checkpoint}"
)

# The worker verifies identity and power via the exact registered Prism Element VM UUID.
ftctl_dr_nutanix_poweroff_for_cutover() (
  local plan="$1" profile="$2" send_shutdown="${3-false}" inventory="" status="" transition=""
  local prism_element prism_nfs_host prism_vm prism_user prism_password prism_insecure
  local N2K_NUTANIX_CONNECT_TIMEOUT=5 N2K_NUTANIX_MAX_TIME=8
  ftctl_dr_nutanix_load_library && ftctl_dr_nutanix_load_context "$plan" "$profile" || return 131
  local inventory_path="/PrismGateway/services/rest/v2.0/vms/${prism_vm}"
  ftctl_dr_nutanix_request GET "$inventory_path" inventory status
  [[ "$status" == 200 && "$(jq -r '.uuid' <<< "$inventory")" == "$prism_vm" ]] || return 131
  case "$(jq -r '.power_state | ascii_downcase' <<< "$inventory")" in
    off) return 0 ;;
    on) [[ "$send_shutdown" == true ]] || return 137 ;;
    *) return 137 ;;
  esac
  transition=ACPI_SHUTDOWN
  if ftctl_dr_runtime_profile_bool_default "$profile" request.force false; then
    transition=OFF
  fi
  n2k_source_vm_set_power_state_v2 "$prism_element" "$prism_user" "$prism_password" \
    "$prism_insecure" "$prism_vm" "$transition" >/dev/null || return 137
  n2k_source_vm_wait_power_off "$prism_element" "$prism_vm" "$prism_user" "$prism_password" \
    "$prism_insecure" 75 3 >/dev/null || return 137
  ftctl_dr_nutanix_request GET "$inventory_path" inventory status
  [[ "$status" == 200 ]] &&
    jq -e --arg vm "$prism_vm" '.uuid == $vm and (.power_state | ascii_downcase) == "off"' \
      <<< "$inventory" >/dev/null || return 137
)

ftctl_dr_nutanix_cleanup_previous_baseline() (
  local plan="$1" run="$2" profile="$3" checkpoint="$4"
  local prism_element prism_nfs_host prism_vm prism_user prism_password prism_insecure
  local prism_uuid='^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$'
  local old_run old_sequence old_uuid owned_name receipt
  IFS=$'\t' read -r old_run old_sequence old_uuid < <(jq -r '.nutanixBaseline.previous // empty | [.run,.sequence,.snapshot.uuid] | @tsv' "$checkpoint")
  [[ -n "${old_run}" ]] || return 0
  [[ "${old_run}" =~ $prism_uuid && "${old_sequence}" =~ ^[1-9][0-9]*$ && "${old_uuid}" =~ $prism_uuid ]] || return 132
  ftctl_dr_nutanix_load_library || return $?
  ftctl_dr_nutanix_load_context "${plan}" "${profile}" || return $?
  owned_name="$(ftctl_dr_nutanix_cycle_name "${plan}" "${old_run}" "${old_sequence}")"
  receipt="$(mktemp "$(dirname "$checkpoint")/.previous-nutanix.XXXXXX")" || return 132
  trap 'rm -f -- "$receipt"' EXIT
  jq -e --arg name "${owned_name}" --arg vm "${prism_vm}" \
    '.nutanixBaseline.previous.snapshot | select(.name == $name and .vm == $vm)' "$checkpoint" > "$receipt" || return 132
  ftctl_dr_nutanix_snapshot_delete "$receipt"
)
