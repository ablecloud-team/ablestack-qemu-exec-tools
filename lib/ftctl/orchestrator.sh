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

ftctl_orchestrator_mark_transport_loss() {
  local vm="${1-}"
  local reason="${2-unknown}"
  local current
  current="$(ftctl_state_get "${vm}" "transport_loss_since" 2>/dev/null || true)"
  if [[ -z "${current}" ]]; then
    ftctl_state_set "${vm}" "transport_loss_since=$(ftctl_now_iso8601)"
  fi
  ftctl_state_set "${vm}" \
    "protection_state=degraded" \
    "last_error=${reason}"
}

ftctl_orchestrator_clear_transport_loss() {
  local vm="${1-}"
  ftctl_state_set "${vm}" \
    "transport_loss_since=" \
    "last_error=" \
    "last_reconcile_ts=$(ftctl_now_iso8601)"
}

ftctl_orchestrator_rearm_allowed() {
  local vm="${1-}"
  local elapsed_since_loss elapsed_since_rearm rearm_count
  elapsed_since_loss="$(ftctl_state_get_elapsed_key_sec "${vm}" "transport_loss_since" 2>/dev/null || echo "0")"
  rearm_count="$(ftctl_state_get "${vm}" "rearm_count" 2>/dev/null || echo "0")"
  [[ "${rearm_count}" =~ ^[0-9]+$ ]] || rearm_count="0"

  if (( elapsed_since_loss < FTCTL_TRANSIENT_NET_GRACE_SEC )); then
    return 1
  fi
  if (( rearm_count >= FTCTL_MAX_REARM_ATTEMPTS )); then
    return 2
  fi

  elapsed_since_rearm="$(ftctl_state_get_elapsed_key_sec "${vm}" "last_rearm_ts" 2>/dev/null || echo "${FTCTL_REARM_BACKOFF_SEC}")"
  if (( elapsed_since_rearm < FTCTL_REARM_BACKOFF_SEC )); then
    return 3
  fi
  return 0
}

ftctl_orchestrator_probe_peer() {
  local host_id_var="${1}"
  local mgmt_ip_var="${2}"
  local reach_var="${3}"
  local record="" host_id="" role="" mgmt_ip="" libvirt_uri="" blockcopy_ip="" xcolo_ctrl="" xcolo_data="" rc=0

  printf -v "${host_id_var}" '%s' ""
  printf -v "${mgmt_ip_var}" '%s' ""
  printf -v "${reach_var}" '%s' "unknown"

  if ! ftctl_cluster_find_peer_record_for_vm record; then
    return 1
  fi

  ftctl_cluster_parse_record "${record}" host_id role mgmt_ip libvirt_uri blockcopy_ip xcolo_ctrl xcolo_data
  : "${role}${libvirt_uri}${blockcopy_ip}${xcolo_ctrl}${xcolo_data}"
  printf -v "${host_id_var}" '%s' "${host_id}"
  printf -v "${mgmt_ip_var}" '%s' "${mgmt_ip}"

  ftctl_cluster_probe_management_reachability "${mgmt_ip}" "1" || rc=$?
  case "${rc}" in
    0) printf -v "${reach_var}" '%s' "reachable" ;;
    1|124) printf -v "${reach_var}" '%s' "unreachable" ;;
    *) printf -v "${reach_var}" '%s' "unknown" ;;
  esac
}

ftctl_orchestrator_handle_transport_issue() {
  local vm="${1-}"
  local mode="${2-}"
  local reason="${3-transport_lost}"
  local peer_host_id="${4-}"
  local peer_reach="${5-unknown}"
  local rearm_rc=0
  local active_side standby_state

  if ftctl_fencing_is_explicit "${vm}"; then
    active_side="$(ftctl_state_get "${vm}" "active_side" 2>/dev/null || echo "primary")"
    standby_state="$(ftctl_state_get "${vm}" "standby_state" 2>/dev/null || echo "unknown")"
    if [[ "${active_side}" == "secondary" ]]; then
      case "${standby_state}" in
        running|start-dry-run|running-network-ok|running-network-unknown)
          ftctl_state_set "${vm}" \
            "protection_state=failed_over" \
            "transport_state=failed_over" \
            "last_error="
          ftctl_log_event "failover" "failover.steady" "ok" "${vm}" "" \
            "reason=source_fenced active_side=secondary standby=${standby_state}"
          return 0
          ;;
      esac
    fi
    ftctl_state_set "${vm}" \
      "protection_state=failing_over" \
      "transport_state=source_fenced" \
      "last_error=source_fenced"
    ftctl_log_event "failover" "failover.pending" "warn" "${vm}" "" \
      "reason=source_fenced peer_host=${peer_host_id}"
    return 0
  fi

  ftctl_orchestrator_mark_transport_loss "${vm}" "${reason}"

  if [[ "${peer_reach}" == "unreachable" ]]; then
    ftctl_state_set "${vm}" "transport_state=peer_unreachable"
    ftctl_log_event "health" "peer.reachability" "warn" "${vm}" "" \
      "peer_host=${peer_host_id} reachability=${peer_reach}"
    return 0
  fi

  if [[ "${FTCTL_PROFILE_AUTO_REARM:-1}" != "1" ]]; then
    ftctl_state_set "${vm}" "transport_state=transient_loss"
    ftctl_log_event "rearm" "rearm.skip" "warn" "${vm}" "" \
      "reason=auto_rearm_disabled peer_host=${peer_host_id}"
    return 0
  fi

  ftctl_orchestrator_rearm_allowed "${vm}" || rearm_rc=$?
  case "${rearm_rc}" in
    0)
      if [[ "${mode}" == "ft" ]]; then
        ftctl_xcolo_rearm "${vm}"
      else
        ftctl_blockcopy_rearm "${vm}"
      fi
      ;;
    1)
      ftctl_state_set "${vm}" "transport_state=transient_loss"
      ftctl_log_event "rearm" "rearm.defer" "warn" "${vm}" "" \
        "reason=grace_window peer_host=${peer_host_id}"
      ;;
    2)
      ftctl_state_set "${vm}" \
        "protection_state=error" \
        "transport_state=rearm_exhausted" \
        "last_error=rearm_attempts_exhausted"
      ftctl_log_event "rearm" "rearm.exhausted" "fail" "${vm}" "" \
        "peer_host=${peer_host_id} max_attempts=${FTCTL_MAX_REARM_ATTEMPTS}"
      ;;
    3)
      ftctl_state_set "${vm}" "transport_state=rearm_backoff"
      ftctl_log_event "rearm" "rearm.defer" "warn" "${vm}" "" \
        "reason=backoff peer_host=${peer_host_id}"
      ;;
    *)
      ftctl_state_set "${vm}" \
        "protection_state=error" \
        "transport_state=unknown" \
        "last_error=rearm_decision_failed"
      ;;
  esac
}

ftctl_orchestrator_protect() {
  local vm="${1-}"
  local rc=0 job_id="${FTCTL_PROTECT_JOB_ID:-}" job_log="${FTCTL_PROTECT_JOB_LOG:-}"
  ftctl_state_init_vm "${vm}"
  if [[ -n "${job_id}" ]]; then
    ftctl_state_set "${vm}" \
      "protect_job_id=${job_id}" \
      "protect_job_pid=$$" \
      "protect_job_state=running" \
      "protect_job_started_at=$(ftctl_now_iso8601)"
    [[ -n "${job_log}" ]] && ftctl_state_set "${vm}" "protect_job_log=${job_log}"
    ftctl_log_event "protect" "protect.job.running" "ok" "${vm}" "" \
      "job_id=${job_id} pid=$$"
  fi

  if [[ "${FTCTL_PROFILE_MODE}" == "ft" ]]; then
    if [[ -n "${job_id}" ]]; then
      ftctl_state_set "${vm}" "xcolo_overlay_generation=${job_id}"
    fi
    ftctl_xcolo_plan_protect "${vm}" || rc=$?
  else
    ftctl_blockcopy_plan_protect "${vm}" || rc=$?
  fi
  if (( rc == 0 )); then
    ftctl_verify_vm "${vm}" || rc=$?
  fi

  if (( rc == 0 )); then
    if [[ -n "${job_id}" ]]; then
      ftctl_state_set "${vm}" \
        "protect_job_state=done" \
        "protect_job_finished_at=$(ftctl_now_iso8601)"
      ftctl_log_event "protect" "protect.job.done" "ok" "${vm}" "0" "job_id=${job_id}"
    fi
    ftctl_state_print_one "${vm}" "0"
    return 0
  fi

  if [[ -n "${job_id}" ]]; then
    ftctl_state_set "${vm}" \
      "protect_job_state=failed" \
      "protect_job_finished_at=$(ftctl_now_iso8601)"
    ftctl_log_event "protect" "protect.job.failed" "fail" "${vm}" "${rc}" "job_id=${job_id}"
  fi
  if [[ -z "$(ftctl_state_get "${vm}" "last_error" 2>/dev/null || true)" ]]; then
    ftctl_state_set "${vm}" "last_error=protect_failed"
  fi
  ftctl_state_print_one "${vm}" "0"
  return "${rc}"
}

ftctl_orchestrator_protect_start() {
  local vm="${1-}"
  local existing_pid existing_state job_id job_log self_bin pid
  local -a args=()

  existing_pid="$(ftctl_state_get "${vm}" "protect_job_pid" 2>/dev/null || true)"
  existing_state="$(ftctl_state_get "${vm}" "protect_job_state" 2>/dev/null || true)"
  if [[ "${existing_pid}" =~ ^[0-9]+$ ]] && kill -0 "${existing_pid}" 2>/dev/null; then
    case "${existing_state}" in
      accepted|running)
        job_id="$(ftctl_state_get "${vm}" "protect_job_id" 2>/dev/null || true)"
        job_log="$(ftctl_state_get "${vm}" "protect_job_log" 2>/dev/null || true)"
        ftctl_log_event "protect" "protect.start" "accepted" "${vm}" "" \
          "reason=already_running job_id=${job_id} pid=${existing_pid}"
        printf '{"command":"protect-start","result":"accepted","vm":"%s","job_id":"%s","pid":%s,"state":"%s","already_running":true,"log":"%s"}\n' \
          "$(ftctl__json_escape "${vm}")" \
          "$(ftctl__json_escape "${job_id}")" \
          "${existing_pid}" \
          "$(ftctl__json_escape "${existing_state}")" \
          "$(ftctl__json_escape "${job_log}")"
        return 0
        ;;
    esac
  fi

  ftctl_state_init_vm "${vm}"
  job_id="$(ftctl_xcolo_new_overlay_generation "${vm}")"
  job_log="${FTCTL_LOG_DIR}/jobs/${job_id}.log"
  self_bin="${FTCTL_SELF_BIN:-/usr/local/bin/ablestack_vm_ftctl}"

  [[ -x "${self_bin}" || -f "${self_bin}" ]] || {
    ftctl_state_set "${vm}" \
      "protect_job_state=failed" \
      "last_error=protect_start_binary_not_found"
    printf '{"command":"protect-start","result":"fail","vm":"%s","reason":"binary_not_found","path":"%s"}\n' \
      "$(ftctl__json_escape "${vm}")" \
      "$(ftctl__json_escape "${self_bin}")"
    return 10
  }

  args=("${self_bin}" "protect" "--vm" "${vm}" "--mode" "${FTCTL_PROFILE_MODE}")
  [[ -n "${FTCTL_PROFILE_SECONDARY_URI:-}" ]] && args+=("--peer" "${FTCTL_PROFILE_SECONDARY_URI}")
  [[ -n "${FTCTL_PROFILE_NAME:-}" ]] && args+=("--profile" "${FTCTL_PROFILE_NAME}")
  [[ -n "${FTCTL_CONFIG_PATH:-}" ]] && args+=("--config" "${FTCTL_CONFIG_PATH}")
  args+=("--json")

  (
    # A live standby resume holds the VM lock while queuing its worker.
    # Close the inherited handle so the worker can acquire its own lock.
    exec 201>&-
    if [[ "${FTCTL_REQUIRE_RELEASED_GRAPH:-0}" == 1 ]]; then
      for ((attempt=0; attempt<50; attempt++)); do
        if [[ "$(ftctl_state_get "${vm}" protect_job_id 2>/dev/null || true)" == "${job_id}" &&
              "$(ftctl_state_get "${vm}" protect_job_state 2>/dev/null || true)" == accepted ]]; then
          break
        fi
        sleep 0.1
      done
      if (( attempt == 50 )); then
        printf '%s\n' 'Live standby protection job was not accepted' > "${job_log}"
        exit 1
      fi
    fi
    export FTCTL_PROTECT_JOB_ID="${job_id}"
    export FTCTL_PROTECT_JOB_LOG="${job_log}"
    exec nohup "${args[@]}" > "${job_log}" 2>&1 < /dev/null
  ) &
  pid=$!
  disown "${pid}" 2>/dev/null || true

  ftctl_state_set "${vm}" \
    "protect_job_id=${job_id}" \
    "protect_job_pid=${pid}" \
    "protect_job_state=accepted" \
    "protect_job_started_at=$(ftctl_now_iso8601)" \
    "protect_job_log=${job_log}" \
    "protection_state=pairing" \
    "transport_state=initializing" \
    "last_error="
  ftctl_log_event "protect" "protect.start" "accepted" "${vm}" "" \
    "job_id=${job_id} pid=${pid} mode=${FTCTL_PROFILE_MODE}"

  printf '{"command":"protect-start","result":"accepted","vm":"%s","job_id":"%s","pid":%s,"state":"accepted","log":"%s"}\n' \
    "$(ftctl__json_escape "${vm}")" \
    "$(ftctl__json_escape "${job_id}")" \
    "${pid}" \
    "$(ftctl__json_escape "${job_log}")"
}

ftctl_orchestrator_check_vm() {
  local vm="${1-}"
  local json="${2-0}"
  local probe local_rc peer_rc result peer_domain_expected standby_domain_state snapshot
  probe="$(ftctl_inventory_check_vm "${vm}")"
  read -r local_rc peer_rc result peer_domain_expected standby_domain_state <<< "${probe}"
  peer_domain_expected="${peer_domain_expected:-true}"
  standby_domain_state="${standby_domain_state:-}"
  snapshot="$(printf '{"command":"check","vm":"%s","result":"ok","inventory_result":"%s","primary_rc":%s,"peer_rc":%s,"peer_domain_expected":%s,"standby_domain_state":"%s","provisioning_backend":"%s","updated":"%s"}' \
    "$(ftctl__json_escape "${vm}")" \
    "$(ftctl__json_escape "${result}")" \
    "${local_rc}" \
    "${peer_rc}" \
    "${peer_domain_expected}" \
    "$(ftctl__json_escape "${standby_domain_state}")" \
    "$(ftctl__json_escape "${FTCTL_PROFILE_PROVISIONING_BACKEND:-libvirt-managed}")" \
    "$(ftctl__json_escape "$(ftctl_now_iso8601)")")"
  ftctl_state_write_json_file "$(ftctl_state_check_path "${vm}")" "${snapshot}"

  if [[ "${json}" == "1" ]]; then
    printf '%s\n' "${snapshot}"
  else
    printf '%s inventory=%s primary_rc=%s peer_rc=%s peer_domain_expected=%s standby_domain_state=%s provisioning_backend=%s\n' \
      "${vm}" "${result}" "${local_rc}" "${peer_rc}" "${peer_domain_expected}" "${standby_domain_state}" \
      "${FTCTL_PROFILE_PROVISIONING_BACKEND:-libvirt-managed}"
  fi
}

ftctl_orchestrator_is_failover_steady_state() {
  local vm="${1-}"
  local mode="${2-}"
  local active_side="${3-}"
  local peer_rc="${4-}"
  local inventory_result="${5-}"
  local standby_domain_state="${6-}"
  local standby_state

  [[ "${mode}" == "ha" ]] || return 1
  [[ "${active_side}" == "secondary" ]] || return 1
  [[ "${FTCTL_PROFILE_PROVISIONING_BACKEND:-libvirt-managed}" == "cloud-managed" ]] || return 1
  [[ "${inventory_result}" == "ok" ]] || return 1
  [[ "${peer_rc}" == "0" ]] || return 1
  ftctl_fencing_is_explicit "${vm}" || return 1

  standby_state="${standby_domain_state:-$(ftctl_state_get "${vm}" "standby_state" 2>/dev/null || echo "unknown")}"
  case "${standby_state}" in
    running|start-dry-run|running-network-ok|running-network-unknown)
      return 0
      ;;
  esac
  return 1
}

ftctl_orchestrator_is_cloud_failback_transition() {
  local vm="${1-}"
  local protection_state="${2-}"
  local transport_state="${3-}"

  [[ "${FTCTL_PROFILE_PROVISIONING_BACKEND:-libvirt-managed}" == "cloud-managed" ]] || return 1
  case "${protection_state}" in
    failing_back)
      return 0
      ;;
  esac
  case "${transport_state}" in
    reverse_syncing|reverse_sync_ready|reverse_sync_cutback_required|reverse_sync_failed|secondary_stopping|finalizing|primary_restoring|cutback_ready|cutback_switching|failback_failed)
      return 0
      ;;
    failed_over|unknown|"")
      if declare -F ftctl_blockcopy_reverse_sync_artifacts_present >/dev/null 2>&1 &&
          ftctl_blockcopy_reverse_sync_artifacts_present "${vm}"; then
        return 0
      fi
      ;;
  esac
  return 1
}

ftctl_orchestrator_is_cloud_failback_awaiting_command() {
  local mode="${1-}"
  local active_side="${2-}"
  local protection_state="${3-}"
  local transport_state="${4-}"
  local fencing_state="${5-}"

  [[ "${FTCTL_PROFILE_PROVISIONING_BACKEND:-libvirt-managed}" == "cloud-managed" ]] || return 1
  [[ "${mode}" == "ha" || "${mode}" == "dr" ]] || return 1
  [[ "${active_side}" == "secondary" ]] || return 1
  [[ "${protection_state}" == "failed_over" ]] || return 1
  [[ "${transport_state}" == "failed_over" ]] || return 1
  case "${fencing_state}" in
    clear|cleared)
      return 0
      ;;
  esac
  return 1
}

# Mold reads the latest 100 VM-scoped events. A host-wide libvirt probe
# has no VM key, and domblklist omits command-line COLO disks.
ftctl_orchestrator_sample_ft_inventory() {
  local vm="$1" now last plan reply="" code=1
  now="$(date +%s)" || return 1
  last="$(ftctl_state_get "$vm" ft_inventory_sample_epoch || true)"
  if [[ "$last" =~ ^[1-9][0-9]{0,10}$ ]] && (( now >= last && now - last < 60 )); then
    return 0
  fi
  ftctl_state_set "$vm" "ft_inventory_sample_epoch=$now" || return 1
  ftctl_local_health 1 "$vm" >/dev/null || true
  plan="$(ftctl_state_get "$vm" xcolo_disk_plan || true)"
  [[ -n "$plan" ]] || return 0
  ftctl_xcolo_qmp "$FTCTL_PROFILE_PRIMARY_URI" "$vm" '{"execute":"query-block"}' reply code || return 1
  if [[ "$code" != 0 ]] || ! jq -e '.return | type == "array"' <<< "$reply" >/dev/null; then
    ftctl_log_event inventory inventory.disks warn "$vm" "" "reason=query_block_unavailable"
  elif jq -e --arg plan "$plan" '
    ($plan | split(";") | map("ftctl-colo-" + split("|")[0]) | sort) as $expected |
    [.return[] | select(.removable == false)] as $disks |
    ($disks | length) > 0 and
    ($disks | map(.inserted["node-name"]) | sort) == $expected and
    all($disks[]; .["io-status"] == "ok" and .inserted.ro == false)
  ' <<< "$reply" >/dev/null; then
    ftctl_log_event inventory inventory.disks ok "$vm" "" "source=query-block"
  else
    ftctl_log_event inventory inventory.disks fail "$vm" "" "reason=unexpected_colo_disk_inventory"
  fi
}

ftctl_orchestrator_reconcile_one() {
  local vm="${1-}"
  local admin mode transport refresh_rc peer_host_id peer_mgmt_ip peer_reach active_side
  local protection_state fencing_state failover_ready
  local inventory_probe local_rc peer_rc inventory_result _peer_domain_expected _standby_domain_state
  if ftctl_state_needs_cloud_ft_recovery "${vm}"; then
    if ftctl_state_exists "${vm}" || ftctl_state_recover_cloud_ft "${vm}" "0" "1" >/dev/null; then
      return 0
    fi
  fi
  admin="$(ftctl_state_get "${vm}" "admin_state" 2>/dev/null || echo "active")"
  [[ "${admin}" == "paused" ]] && {
    ftctl_log_event "rearm" "reconcile.skip" "skip" "${vm}" "" "reason=admin_paused"
    return 0
  }

  mode="$(ftctl_state_get "${vm}" "mode" 2>/dev/null || echo "")"
  transport="$(ftctl_state_get "${vm}" "transport_state" 2>/dev/null || echo "unknown")"
  active_side="$(ftctl_state_get "${vm}" "active_side" 2>/dev/null || echo "primary")"
  protection_state="$(ftctl_state_get "${vm}" "protection_state" 2>/dev/null || echo "")"
  fencing_state="$(ftctl_state_get "${vm}" "fencing_state" 2>/dev/null || echo "clear")"
  failover_ready="$(ftctl_state_get "${vm}" "failover_ready" 2>/dev/null || echo "")"

  if [[ "${mode}" == "ft" ]]; then
    case "$(ftctl_state_get "${vm}" xcolo_failback_retry 2>/dev/null || true)" in
      cutback|reprotect)
        # The last failback verified which side can serve. Preserve its recovery decision and failure evidence.
        return 0
        ;;
      operator)
        case "$(ftctl_state_get "${vm}" xcolo_failback_stage 2>/dev/null || true)" in
          primary-stop-unconfirmed)
            ftctl_xcolo_reconcile_cutback_secondary "${vm}" || true
            ;;
          reprotect-failed)
            ftctl_xcolo_reconcile_reprotect_retry "${vm}" || true
            ;;
        esac
        return 0
        ;;
    esac
  fi

  if [[ ( "${mode}" == "ha" || "${mode}" == "dr" ) && "${active_side}" == "primary" && "${protection_state}" == "failing_over" ]]; then
    case "${fencing_state}" in
      required|manual-required|manual-fenced)
        case "${failover_ready}" in
          1|true|yes)
            ftctl_state_set "${vm}" "last_reconcile_ts=$(ftctl_now_iso8601)"
            ftctl_log_event "failover" "reconcile.defer" "skip" "${vm}" "" \
              "reason=manual_fence_in_progress protection=${protection_state} transport=${transport} fencing=${fencing_state} readiness=marker"
            return 0
            ;;
        esac
        ;;
    esac
  fi

  ftctl_profile_load_vm "${vm}"
  ftctl_profile_apply_cli "${vm}" "${mode}" "" ""
  ftctl_profile_validate "${vm}"
  ftctl_cluster_load || true
  ftctl_orchestrator_probe_peer peer_host_id peer_mgmt_ip peer_reach || true
  : "${peer_mgmt_ip}"
  ftctl_state_set "${vm}" "last_reconcile_ts=$(ftctl_now_iso8601)"

  protection_state="$(ftctl_state_get "${vm}" "protection_state" 2>/dev/null || echo "${protection_state}")"
  transport="$(ftctl_state_get "${vm}" "transport_state" 2>/dev/null || echo "${transport}")"
  active_side="$(ftctl_state_get "${vm}" "active_side" 2>/dev/null || echo "${active_side}")"
  fencing_state="$(ftctl_state_get "${vm}" "fencing_state" 2>/dev/null || echo "${fencing_state}")"

  # Older builds recorded complete as soon as both roles appeared.
  # Never run the generic recovery/teardown path for a serving cutback.
  if [[ "$mode" == ft && "$active_side" == primary &&
        "$(ftctl_state_get "$vm" xcolo_steady_state_gate 2>/dev/null || true)" == pending ]]; then
    local cutback_stage cutback_gen cutback_peer
    cutback_stage="$(ftctl_state_get "$vm" xcolo_failback_stage 2>/dev/null || true)"
    if [[ ( "$cutback_stage" == complete && "$protection_state" == colo_running &&
            "$transport" == mirroring && "$fencing_state" == clear ) ||
          ( "$cutback_stage" == reprotect && "$protection_state" == pairing &&
            "$transport" == establishing ) ]]; then
      cutback_gen="$(ftctl_state_get "$vm" xcolo_overlay_generation 2>/dev/null || true)"
      cutback_peer="$(ftctl_state_get "$vm" secondary_vm_name 2>/dev/null || true)"
      ftctl_xcolo_verify_cutback_generation "$vm" "$cutback_peer" "$cutback_gen" || return $?
      if [[ "$cutback_stage" == reprotect ]]; then
        ftctl_xcolo_complete_cutback_reprotection "$vm" "$cutback_gen" || return 1
      fi
      return 0
    fi
  fi

  if [[ "${mode}" == "ft" && "${protection_state}" == "pairing" && "${transport}" == "establishing" ]]; then
    ftctl_xcolo_reconcile_pending_runtime "${vm}"
    return 0
  fi

  if [[ "${mode}" == "ft" && ( "${protection_state}" == "error" || "${transport}" == "failed" ) ]]; then
    if declare -F ftctl_xcolo_preserve_runtime_error >/dev/null 2>&1; then
      ftctl_xcolo_preserve_runtime_error "${vm}"
    fi
    ftctl_state_set "${vm}" "last_healthy_ts=$(ftctl_now_iso8601)"
    ftctl_log_event "health" "reconcile.defer" "warn" "${vm}" "" \
      "reason=ft_runtime_failure_preserved protection=${protection_state} transport=${transport}"
    return 0
  fi

  if ftctl_orchestrator_is_cloud_failback_awaiting_command "${mode}" "${active_side}" "${protection_state}" "${transport}" "${fencing_state}"; then
    ftctl_state_set "${vm}" "last_healthy_ts=$(ftctl_now_iso8601)"
    ftctl_log_event "failback" "failback.await-command" "ok" "${vm}" "" \
      "reason=cloud_managed_manual_fence_released active_side=${active_side} protection=${protection_state} transport=${transport} fencing=${fencing_state}"
    return 0
  fi
  if [[ "${mode}" != "ft" ]] && ftctl_orchestrator_is_cloud_failback_transition "${vm}" "${protection_state}" "${transport}"; then
    case "${transport}" in
      reverse_syncing|reverse_sync_ready|reverse_sync_cutback_required|failed_over|unknown|"")
        refresh_rc=0
        ftctl_blockcopy_refresh_and_classify "${vm}" || refresh_rc=$?
        transport="$(ftctl_state_get "${vm}" "transport_state" 2>/dev/null || echo "${transport}")"
        case "${refresh_rc}" in
          0|11|23)
            ftctl_state_set "${vm}" "last_healthy_ts=$(ftctl_now_iso8601)"
            ftctl_log_event "failback" "reconcile.reverse-sync" "ok" "${vm}" "" \
              "transport=${transport} refresh_rc=${refresh_rc}"
            return 0
            ;;
          *)
            ftctl_state_set "${vm}" \
              "protection_state=error" \
              "transport_state=reverse_sync_failed" \
              "last_error=reverse_sync_refresh_failed"
            ftctl_log_event "failback" "reconcile.reverse-sync" "fail" "${vm}" "" \
              "transport=${transport} refresh_rc=${refresh_rc} peer_host=${peer_host_id} peer_reach=${peer_reach}"
            return 0
            ;;
        esac
        ;;
      reverse_sync_failed)
        ftctl_state_set "${vm}" "last_healthy_ts=$(ftctl_now_iso8601)"
        ftctl_log_event "failback" "reconcile.defer" "warn" "${vm}" "" \
          "reason=cloud_failback_failure_preserved transport=${transport}"
        return 0
        ;;
      *)
        ftctl_state_set "${vm}" "last_healthy_ts=$(ftctl_now_iso8601)"
        ftctl_log_event "failback" "reconcile.defer" "ok" "${vm}" "" \
          "reason=cloud_failback_transition transport=${transport}"
        return 0
        ;;
    esac
  fi

  inventory_probe="$(ftctl_inventory_check_vm "${vm}")"
  read -r local_rc peer_rc inventory_result _peer_domain_expected _standby_domain_state <<< "${inventory_probe}"
  : "${peer_rc}${inventory_result}"

  if ftctl_orchestrator_is_failover_steady_state "${vm}" "${mode}" "${active_side}" "${peer_rc}" "${inventory_result}" "${_standby_domain_state}"; then
    ftctl_state_set "${vm}" \
      "protection_state=failed_over" \
      "transport_state=failed_over" \
      "last_error=" \
      "last_healthy_ts=$(ftctl_now_iso8601)"
    ftctl_log_event "failover" "failover.steady" "ok" "${vm}" "" \
      "reason=source_fenced active_side=secondary standby=${_standby_domain_state:-unknown}"
    return 0
  fi

  if [[ ( "${mode}" == "ha" || "${mode}" == "dr" ) && "${active_side}" == "primary" && "${local_rc}" != "0" ]]; then
    if [[ "${FTCTL_PROFILE_PROVISIONING_BACKEND:-libvirt-managed}" == "cloud-managed" ]]; then
      ftctl_state_set "${vm}" \
        "last_error=cloud_managed_failover_candidate" \
        "failover_candidate_reason=primary_domain_missing" \
        "failover_candidate_ts=$(ftctl_now_iso8601)"
      ftctl_log_event "failover" "cloud_managed.failover_candidate" "warn" "${vm}" "" \
        "reason=primary_domain_missing mode=${mode} peer_host=${peer_host_id} controller=cloud"
      return 0
    fi
  fi

  if [[ "${mode}" == "ha" && "${active_side}" == "primary" && "${local_rc}" != "0" ]]; then
    ftctl_log_event "failover" "failover.auto" "warn" "${vm}" "" \
      "reason=primary_domain_missing peer_host=${peer_host_id}"
    ftctl_failover_request "${vm}" "primary_domain_missing"
    return 0
  fi

  refresh_rc=0
  if [[ "${mode}" != "ft" ]]; then
    ftctl_blockcopy_refresh_and_classify "${vm}" || refresh_rc=$?
    transport="$(ftctl_state_get "${vm}" "transport_state" 2>/dev/null || echo "${transport}")"
  fi

  if [[ "${mode}" != "ft" ]]; then
    case "${refresh_rc}" in
      0|11)
        ftctl_orchestrator_clear_transport_loss "${vm}"
        ftctl_state_set "${vm}" "last_healthy_ts=$(ftctl_now_iso8601)"
        ftctl_log_event "health" "reconcile.tick" "ok" "${vm}" "" \
          "mode=${mode} transport=${transport} peer_host=${peer_host_id} peer_reach=${peer_reach}"
        ;;
      *)
        ftctl_orchestrator_handle_transport_issue "${vm}" "${mode}" "blockcopy_transport_lost" "${peer_host_id}" "${peer_reach}"
        ;;
    esac
    return 0
  fi

  if [[ "$protection_state" == colo_running && "$active_side" == primary &&
        "$transport" == mirroring && -f "$(ftctl_state_path "$vm").mirror" ]]; then
    local monitor_rc=0
    ftctl_xcolo_mirror_scan "$vm" active || monitor_rc=$?
    if ((monitor_rc == 2)); then
      ftctl_xcolo_mirror_transition "$vm" "$(ftctl_state_get "$vm" xcolo_overlay_generation || true)" check_unavailable || true
    fi
    # Keep the active writer unchanged. Do not feed a mirror notice into fencing.
    ((monitor_rc == 0)) || return 0
  fi
  if [[ "$protection_state" == colo_running && "$active_side" == primary && "$transport" == mirroring ]]; then
    # Observability only. Never use sampling failure to trigger fencing.
    ftctl_orchestrator_sample_ft_inventory "$vm" || true
  fi
  case "${transport}" in
    broken|lost|disconnected|rearm-requested|colo_rearming|transient_loss|rearm_backoff)
      ftctl_orchestrator_handle_transport_issue "${vm}" "${mode}" "xcolo_transport_lost" "${peer_host_id}" "${peer_reach}"
      ;;
    *)
      ftctl_orchestrator_clear_transport_loss "${vm}"
      ftctl_state_set "${vm}" "last_healthy_ts=$(ftctl_now_iso8601)"
      ftctl_log_event "health" "reconcile.tick" "ok" "${vm}" "" \
        "mode=${mode} transport=${transport} peer_host=${peer_host_id} peer_reach=${peer_reach}"
      ;;
  esac
}

ftctl_orchestrator_reconcile() {
  local vm="${1-}"
  local json="${2-0}"
  local f name lock_file profile_path rc check_rc
  if [[ -n "${vm}" ]]; then
    lock_file="$(ftctl_lock_path_for_command "reconcile" "${vm}")"
    CLI_COMMAND="reconcile" CLI_VM="${vm}" ftctl_lock_acquire "${lock_file}" || {
      ftctl_log_event "lock" "reconcile.skip" "skip" "${vm}" "${EXIT_LOCKED:-20}" \
        "reason=vm_locked lock_file=${lock_file}"
      ftctl_state_print_one "${vm}" "${json}"
      return 0
    }

    rc=0
    set +e
    ftctl_orchestrator_reconcile_one "${vm}"
    rc=$?
    set -e
    if (( rc != 0 )); then
      ftctl_log_event "health" "reconcile.error" "warn" "${vm}" "${rc}" \
        "reason=reconcile_failed"
      ftctl_lock_release
      ftctl_state_print_one "${vm}" "${json}"
      return 0
    fi

    check_rc=0
    if ! ftctl_state_needs_cloud_ft_recovery "${vm}" && ftctl_profile_load_vm "${vm}" 2>/dev/null; then
      set +e
      ftctl_orchestrator_check_vm "${vm}" "1" >/dev/null
      check_rc=$?
      set -e
      if (( check_rc != 0 )); then
        ftctl_log_event "check" "reconcile.check" "warn" "${vm}" "${check_rc}" \
          "reason=check_failed"
      fi
    fi
    ftctl_lock_release
    ftctl_local_health "1" "${vm}" >/dev/null || true
    ftctl_state_print_one "${vm}" "${json}"
    return 0
  fi

  ftctl_local_health "1" "${vm}" >/dev/null || true
  shopt -s nullglob
  for profile_path in "${FTCTL_PROFILE_DIR}"/*.conf; do
    name="$(basename "${profile_path}" .conf)"
    ftctl_state_exists "${name}" && continue
    [[ -f "$(ftctl_standby_generated_xml_path "${name}")" ]] || continue
    lock_file="$(ftctl_lock_path_for_command "reconcile" "${name}")"
    CLI_COMMAND="reconcile" CLI_VM="${name}" ftctl_lock_acquire "${lock_file}" || continue
    if ! ftctl_state_exists "${name}"; then
      ftctl_state_recover_cloud_ft "${name}" "0" "1" >/dev/null || true
    fi
    ftctl_lock_release
  done
  for f in "${FTCTL_STATE_DIR}"/*.state; do
    name="$(basename "${f}" .state)"
    profile_path="$(ftctl_profile_path "${name}")"
    if [[ ! -f "${profile_path}" ]]; then
      ftctl_log_event "profile" "reconcile.skip" "skip" "${name}" "" \
        "reason=missing_profile state_file=${f} profile_file=${profile_path}"
      continue
    fi

    lock_file="$(ftctl_lock_path_for_command "reconcile" "${name}")"
    CLI_COMMAND="reconcile" CLI_VM="${name}" ftctl_lock_acquire "${lock_file}" || {
      ftctl_log_event "lock" "reconcile.skip" "skip" "${name}" "${EXIT_LOCKED:-20}" \
        "reason=vm_locked lock_file=${lock_file}"
      continue
    }

    rc=0
    set +e
    ftctl_orchestrator_reconcile_one "${name}"
    rc=$?
    set -e
    if (( rc != 0 )); then
      ftctl_log_event "health" "reconcile.error" "warn" "${name}" "${rc}" \
        "reason=reconcile_failed"
      ftctl_lock_release
      continue
    fi

    check_rc=0
    if ! ftctl_state_needs_cloud_ft_recovery "${name}" && ftctl_profile_load_vm "${name}" 2>/dev/null; then
      set +e
      ftctl_orchestrator_check_vm "${name}" "1" >/dev/null
      check_rc=$?
      set -e
      if (( check_rc != 0 )); then
        ftctl_log_event "check" "reconcile.check" "warn" "${name}" "${check_rc}" \
          "reason=check_failed"
      fi
    fi
    ftctl_lock_release
    if [[ "${json}" == "1" ]]; then
      ftctl_state_emit_json_one "${name}" "ok"
    else
      ftctl_state_print_one "${name}" "0" "0"
    fi
  done
  shopt -u nullglob
}
