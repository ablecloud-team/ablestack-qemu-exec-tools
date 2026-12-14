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

# Each caller holds this VM's admission lock. Providers that cannot positively
# attribute their readings to this execution must report UNKNOWN.
hangctl_load_observation_policy() {
  local vm=$1 identity=$2
  if declare -F hangctl_resolve_policy >/dev/null; then
    hangctl_resolve_policy "$vm" "$identity"
  else
    HANGCTL_EFFECTIVE_MODE=observe
    HANGCTL_REQUESTED_MODE=observe
    HANGCTL_POLICY_VERSION=baseline
    HANGCTL_EFFECTIVE_WINDOW="$HANGCTL_CONFIRM_WINDOW_SEC"
    HANGCTL_WORKER_REQUIRED=0
    HANGCTL_POLICY_DETAIL='policy_reason=observation_only'
  fi
}

hangctl_read_signals() {
  local vm=$1 identity=$2 failed=$3 ping=0
  HANGCTL_WORKER_STATE=UNSUPPORTED
  HANGCTL_WORKER_DETAIL='worker_reason=not_required'
  if [[ "$HANGCTL_WORKER_REQUIRED" == 1 ]]; then
    HANGCTL_WORKER_STATE=UNKNOWN
    hangctl_sample_worker "$vm" "$identity" || return 1
  fi
  if [[ "$failed" == 1 || -e "$HANGCTL_STATE_DIR/$vm.recovery" || "$HANGCTL_REQUESTED_MODE" != observe ||
        "${HANGCTL_QGA_PROBE_ENABLED:-0}" == 1 ]]; then
    ping=1
  fi
  hangctl_sample_guest "$vm" "$identity" "$ping" || return 1
  hangctl_sample_activity "$vm" "$identity" || return 1
  hangctl_shared_health "$vm" "$identity" "$failed" || return 1
}

# A timeout alone, even a repeated timeout, can never make this test true.
# T means job-control stop. D, t (traced), starvation and idle are inconclusive.
# Only a pre-authorized execution with prior guest progress can be recovered.
hangctl_stop_proven() {
  [[ "$HANGCTL_SHARED_STATE" == OK && "$HANGCTL_CPU_STATE" == STOPPED &&
     "$HANGCTL_NET_STATE" == NO_PROGRESS && "$HANGCTL_DISK_STATE" == NO_PROGRESS &&
     "$HANGCTL_DISK_AUX" == 0 && "$HANGCTL_QGA_STATE" != ALIVE ]] || return 1
  if [[ "$HANGCTL_WORKER_REQUIRED" == 1 ]]; then
    [[ "$HANGCTL_WORKER_STATE" == STALE ]] || return 1
  else
    # Never count the two libvirt timeouts as two independent failures.
    # Require a verified host process stop plus loss of a known guest heartbeat.
    [[ "$HANGCTL_QGA_STATE" == TIMEOUT && " $HANGCTL_GUEST_DETAIL " == *' qga_prior=1 '* ]] || return 1
  fi
}

hangctl_positive_progress() {
  [[ "$HANGCTL_QGA_STATE" == ALIVE || "$HANGCTL_WORKER_STATE" == PROGRESS ||
     "$HANGCTL_NET_STATE" == PROGRESS ||
     ( "$HANGCTL_DISK_STATE" == PROGRESS && "$HANGCTL_DISK_AUX" == 0 ) ]]
}

hangctl_classify_sample() {
  local status="$1" rc="$2"
  HANGCTL_OBSERVATION_STATE=UNKNOWN
  HANGCTL_REASON=unverified
  HANGCTL_SIGNAL=UNKNOWN
  if [[ "$HANGCTL_WORKER_STATE" == PROTECTED ]]; then
    HANGCTL_OBSERVATION_STATE=PROTECTED
    HANGCTL_REASON=worker_maintenance
  elif [[ "$HANGCTL_SHARED_STATE" =~ ^(HOST_DEGRADED|STORAGE_DEGRADED|IO_STALLED)$ ]]; then
    HANGCTL_OBSERVATION_STATE="$HANGCTL_SHARED_STATE"
    HANGCTL_REASON=shared_guard
  elif [[ "$status" == running && "$rc" == 0 ]]; then
    HANGCTL_SIGNAL=ACTIVE
    HANGCTL_OBSERVATION_STATE=HEALTHY
    HANGCTL_REASON=qmp_running
    if [[ "$HANGCTL_WORKER_STATE" == STALE ||
          ( "$HANGCTL_QGA_STATE" == TIMEOUT && " $HANGCTL_GUEST_DETAIL " == *' qga_prior=1 '* ) ]]; then
      HANGCTL_OBSERVATION_STATE=GUEST_UNRESPONSIVE
      HANGCTL_REASON=guest_probe
    fi
  elif hangctl_positive_progress; then
    HANGCTL_OBSERVATION_STATE=QMP_DEGRADED
    HANGCTL_SIGNAL=ACTIVE
    HANGCTL_REASON=guest_activity
  elif [[ -z "$status" && "$rc" =~ ^(124|137|143)$ ]] && hangctl_stop_proven; then
    HANGCTL_OBSERVATION_STATE=SUSPECT
    HANGCTL_SIGNAL=STOPPED
    HANGCTL_REASON=execution_stopped
  elif [[ "$HANGCTL_CPU_STATE" == PROGRESS ]]; then
    HANGCTL_REASON=cpu_activity_inconclusive
  elif [[ "$HANGCTL_DISK_AUX" == 1 ]]; then
    HANGCTL_REASON=buffered_or_shared_io
  fi
}

# A global scan can miss a delayed completion when a transient VM has vanished.
# Reconcile the old identity, even when there is no new running domain to scan.
hangctl_reconcile_claim() {
  local file=$1 vm=$2 old ts boot incident result extra
  read -r boot old ts incident result extra < "$file" || return 1
  [[ "$boot" == "$(hangctl_boot_id)" && -z "$extra" && "$ts" =~ ^[1-9][0-9]{0,11}$ &&
     "$old" =~ ^[0-9a-f-]{36}:[1-9][0-9]*:[0-9]+$ && "$incident" =~ ^[A-Za-z0-9_-]+$ ]] || return 1
  HANGCTL_CLAIM_RESULT=$result
  HANGCTL_CLAIM_TS=$ts
  HANGCTL_CLAIM_ID=$incident
  HANGCTL_CLAIM_IDENTITY=$old
  case "$result" in
    stopped|recovered) return 0 ;;
    pending|stop_unconfirmed)
      if hangctl_verify_vm_stopped "$vm" "$incident" "$old"; then
        hangctl_atomic_record "$file" "$boot" "$old" "$ts" "$incident" stopped || return 1
        HANGCTL_CLAIM_RESULT=stopped
      fi ;;
    *) return 1 ;;
  esac
}

hangctl_reconcile_missing() (
  local vm=$1 claim boot old rest uuid root fd
  [[ "$vm" =~ ^[[:alnum:]_.:-]+$ ]] || return 1
  claim="$HANGCTL_STATE_DIR/$vm.recovery"
  [[ -f "$claim" && ! -L "$claim" ]] || return 0
  read -r boot old rest < "$claim" || return 1
  uuid="${old%%:*}"
  [[ "$uuid" =~ ^[0-9a-f-]{36}$ && "$boot" == "$(hangctl_boot_id)" ]] || return 1
  [[ "$rest" =~ [[:space:]](pending|stop_unconfirmed)$ ]] || return 0
  # A vanished transient domain has no domuuid. Serialize on its saved UUID.
  root="${HANGCTL_OPERATION_ROOT:-/run/ablestack-vm-operations}"
  local dir
  for dir in "$root" "$root/locks"; do
    [[ -d "$dir" && ! -L "$dir" && "$(stat -c '%u:%a' "$dir")" == "$EUID:700" ]] || return 1
  done
  [[ ! -L "$root/locks/$uuid.lock" ]] || return 1
  exec {fd}>>"$root/locks/$uuid.lock" || return 1
  flock -n "$fd" || return 0
  [[ "$(cat "$claim")" == "$boot $old $rest" ]] || return 0
  hangctl_reconcile_claim "$claim" "$vm"
)

hangctl_sweep_missing() {
  local file vm live
  local -A present=()
  for live in "$@"; do [[ -z "$live" ]] || present["$live"]=1; done
  for file in "$HANGCTL_STATE_DIR"/*.recovery "$HANGCTL_STATE_DIR"/*.state; do
    [[ -f "$file" && ! -L "$file" ]] || continue
    vm="${file##*/}"
    vm="${vm%.*}"
    [[ "$vm" =~ ^[[:alnum:]_.:-]+$ && -z "${present[$vm]-}" ]] || continue
    [[ -z "${HANGCTL_TARGET_VM-}" || "$vm" == "$HANGCTL_TARGET_VM" ]] || continue
    if [[ "$file" == *.recovery ]]; then
      hangctl_reconcile_missing "$vm" || hangctl_log_event state vm.recovery warn "$vm" '' '' 'reason=unverified_claim'
    else
      hangctl_state_reset_vm "$vm"
    fi
  done
}

hangctl_claim_guard() {
  local vm=$1 identity=$2 now=$3 file="$HANGCTL_STATE_DIR/$1.recovery"
  [[ -e "$file" ]] || return 0
  if ! hangctl_reconcile_claim "$file" "$vm"; then
    HANGCTL_OBSERVATION_STATE=UNKNOWN
    HANGCTL_REASON=invalid_recovery_record
  elif [[ "$HANGCTL_CLAIM_RESULT" != recovered ]]; then
    if [[ "$HANGCTL_OBSERVATION_STATE" == HEALTHY && "$identity" != "$HANGCTL_CLAIM_IDENTITY" &&
          "${identity%%:*}" == "${HANGCTL_CLAIM_IDENTITY%%:*}" ]] &&
       hangctl_original_process_gone "$HANGCTL_CLAIM_IDENTITY" &&
       [[ "$HANGCTL_QGA_STATE" == ALIVE || "$HANGCTL_WORKER_STATE" == PROGRESS ]]; then
      hangctl_atomic_record "$file" "$HANGCTL_BOOT_ID" "$HANGCTL_CLAIM_IDENTITY" \
        "$HANGCTL_CLAIM_TS" "$HANGCTL_CLAIM_ID" recovered || return 1
      HANGCTL_OBSERVATION_STATE=RECOVERED
      HANGCTL_REASON=guest_recovered
    else
      HANGCTL_OBSERVATION_STATE=RECOVERING
      HANGCTL_REASON="$HANGCTL_CLAIM_RESULT"
    fi
    HANGCTL_INCIDENT_ID="$HANGCTL_CLAIM_ID"
  elif (( now-HANGCTL_CLAIM_TS < HANGCTL_RETRY_SEC )) && [[ "$HANGCTL_SIGNAL" == STOPPED ]]; then
    HANGCTL_OBSERVATION_STATE=RECOVERING
    HANGCTL_REASON=cooldown
  else
    return 0
  fi
  HANGCTL_SIGNAL=UNKNOWN
}

# All destructive paths re-read live policy, identity, operator protections and
# samples. The durable reservation is made before dispatching the first command.
hangctl_liveness_authorize() {
  local vm=$1 identity=$2 phase=$3 file="$HANGCTL_STATE_DIR/$1.recovery"
  local version="$HANGCTL_POLICY_VERSION" stamp
  [[ "$HANGCTL_CONFIRMATIONS" -ge 3 && "$HANGCTL_SIGNAL" == STOPPED ]] || return 1
  [[ "$HANGCTL_OBSERVATION_STATE" == HANG_CONFIRMED && "$HANGCTL_IDENTITY" == "$identity" &&
     "$HANGCTL_INCIDENT_ID" == "$HANGCTL_ACTION_INCIDENT" && "$HANGCTL_DRY_RUN" == 0 ]] || return 1
  hangctl_load_observation_policy "$vm" "$identity" || return 1
  [[ "$HANGCTL_EFFECTIVE_MODE" == auto && "$version" == "$HANGCTL_POLICY_VERSION" ]] || return 1
  hangctl_read_signals "$vm" "$identity" 1 || return 1
  hangctl_stop_proven || return 1
  hangctl_load_observation_policy "$vm" "$identity" || return 1
  [[ "$HANGCTL_EFFECTIVE_MODE" == auto && "$version" == "$HANGCTL_POLICY_VERSION" ]] || return 1
  hangctl_action_check_protection "$vm" "$identity" || return 1
  stamp=$(hangctl_mono_sec) || return 1
  (( stamp >= HANGCTL_DECISION_SEC && stamp-HANGCTL_DECISION_SEC <= HANGCTL_SAMPLE_MAX_AGE_SEC )) || return 1
  case "$phase" in
    pre_action|dump) return 0 ;;
    destroy)
      if [[ -e "$file" ]]; then
        hangctl_reconcile_claim "$file" "$vm" || return 1
        [[ "$HANGCTL_CLAIM_RESULT" == recovered ]] && (( stamp-HANGCTL_CLAIM_TS >= HANGCTL_RETRY_SEC )) || return 1
      fi
      hangctl_atomic_record "$file" "$HANGCTL_BOOT_ID" "$identity" "$stamp" "$HANGCTL_INCIDENT_ID" pending ;;
    term|kill)
      hangctl_reconcile_claim "$file" "$vm" || return 1
      [[ "$HANGCTL_CLAIM_RESULT" == pending && "$HANGCTL_CLAIM_IDENTITY" == "$identity" &&
         "$HANGCTL_CLAIM_ID" == "$HANGCTL_INCIDENT_ID" ]] ;;
    *) return 1 ;;
  esac
}

hangctl_focus_activity_locked() {
  local vm=$1 identity op detail dom guard_reason guard_detail ft_rc=0
  local HANGCTL_WORKER_STATE=UNSUPPORTED
  identity=$(hangctl_qemu_identity "$vm") || { hangctl_clear_liveness "$vm"; return; }
  if [[ "$identity" != "$HANGCTL_FOCUS_IDENTITY" || "${identity%%:*}" != "$HANGCTL_OPERATION_LOCK_UUID" ]]; then
    hangctl_clear_liveness "$vm"
    return
  fi
  hangctl_probe_operation "$vm" op detail dom
  hangctl_ftctl_guard_should_skip_action "$vm" focus guard_reason guard_detail || ft_rc=$?
  if [[ "$op" != NONE || "$(hangctl_classify_protection "$dom")" != NONE || "$ft_rc" != 1 ]]; then
    hangctl_clear_liveness "$vm"
    return
  fi
  hangctl_sample_guest "$vm" "$identity" 0 || return 1
  hangctl_sample_activity "$vm" "$identity" || return 1
  hangctl_log_event detect vm.activity ok "$vm" '' '' \
    "scope=focus net_state=$HANGCTL_NET_STATE disk_state=$HANGCTL_DISK_STATE cpu=$HANGCTL_CPU_STATE $HANGCTL_ACTIVITY_DETAIL"
  # Intermediate activity (or an invalid measurement) vetoes a continuous
  # stop even if QMP is still pending. Never increment full-sample counts.
  if [[ "$HANGCTL_NET_STATE" != NO_PROGRESS || "$HANGCTL_DISK_STATE" != NO_PROGRESS ||
        "$HANGCTL_CPU_STATE" != STOPPED || "$HANGCTL_IO_STATE" != OK ]]; then
    local at
    at=$(hangctl_mono_sec) || return 1
    hangctl_load_observation_policy "$vm" "$identity" || return 1
    hangctl_timeline_read "$vm" "$identity" "$at" "$HANGCTL_POLICY_VERSION" || return 1
    HANGCTL_HALT_SINCE=0
    HANGCTL_CONFIRMATIONS=0
    if hangctl_positive_progress; then HANGCTL_LAST_ACTIVITY=$at; fi
    hangctl_timeline_write "$vm" "$identity" "$at" "$HANGCTL_POLICY_VERSION" "$HANGCTL_PREVIOUS_STATE"
  fi
}

hangctl_liveness_evaluate() {
  local vm=$1 identity=$2 dom=$3 status=$4 rc=$5 do_action=$6 failed=1 now verdict=DEFER
  local previous action_rc=0 prior_policy
  HANGCTL_OBSERVATION_VM=$vm
  HANGCTL_IDENTITY=$identity
  HANGCTL_OBSERVATION_STATE=UNKNOWN
  [[ "$status" != running || "$rc" != 0 ]] || failed=0
  hangctl_load_observation_policy "$vm" "$identity" || return 1
  prior_policy=$HANGCTL_POLICY_VERSION
  hangctl_read_signals "$vm" "$identity" "$failed" || { hangctl_clear_liveness "$vm"; return 1; }
  now=$(hangctl_mono_sec) || return 1
  HANGCTL_DECISION_SEC=$now
  hangctl_timeline_read "$vm" "$identity" "$now" "$prior_policy" || return 1
  previous=$HANGCTL_PREVIOUS_STATE
  hangctl_classify_sample "$status" "$rc"
  hangctl_claim_guard "$vm" "$identity" "$now" || return 1
  if [[ "$HANGCTL_OBSERVATION_STATE" != HEALTHY && -z "$HANGCTL_INCIDENT_ID" ]]; then
    HANGCTL_INCIDENT_ID=$(hangctl_new_incident_id) || return 1
  fi
  hangctl_timeline_advance "$now" "$failed" "$HANGCTL_SIGNAL" "$HANGCTL_EFFECTIVE_WINDOW"
  if [[ "$HANGCTL_SIGNAL" == STOPPED ]] && (( HANGCTL_CONFIRMATIONS >= 3 )); then
    HANGCTL_OBSERVATION_STATE=HANG_CONFIRMED
    HANGCTL_REASON=independent_stop
    if [[ "$HANGCTL_EFFECTIVE_MODE" == auto && "$do_action" == 1 && "$HANGCTL_DRY_RUN" == 0 ]]; then
      verdict=ALLOW
    fi
  fi
  if [[ "$HANGCTL_OBSERVATION_STATE" == HEALTHY ]]; then
    hangctl_state_touch_heartbeat "$vm"
    hangctl_log_event detect vm.heartbeat ok "$vm" "$HANGCTL_INCIDENT_ID" '' 'reason=healthy status=running'
  fi
  if [[ "$failed" == 1 && "$HANGCTL_OBSERVATION_STATE" != PROTECTED ]]; then
    hangctl_focus_set "$vm" "$identity" || return 1
  else
    hangctl_focus_clear "$vm"
  fi
  local incident="$HANGCTL_INCIDENT_ID"
  if [[ "$HANGCTL_OBSERVATION_STATE" == HEALTHY || "$HANGCTL_OBSERVATION_STATE" == RECOVERED ]]; then
    HANGCTL_INCIDENT_ID=''
  fi
  hangctl_timeline_write "$vm" "$identity" "$now" "$prior_policy" "$HANGCTL_OBSERVATION_STATE" || return 1
  HANGCTL_INCIDENT_ID="$incident"
  hangctl_log_event detect vm.activity ok "$vm" "$incident" '' \
    "net_state=$HANGCTL_NET_STATE disk_state=$HANGCTL_DISK_STATE $HANGCTL_ACTIVITY_DETAIL $HANGCTL_GUEST_DETAIL $HANGCTL_SHARED_DETAIL $HANGCTL_WORKER_DETAIL"
  if (( failed )); then
    hangctl_log_event detect vm.status_check warn "$vm" "$incident" '' \
      "decision=$HANGCTL_OBSERVATION_STATE duration_sec=$HANGCTL_QMP_AGE confirm_window=$HANGCTL_EFFECTIVE_WINDOW qmp_rc=$rc"
  fi
  HANGCTL_DIAGNOSTIC_DETAIL=''
  if declare -F hangctl_record_diagnostic >/dev/null; then
    hangctl_record_diagnostic "$vm" "$identity" "$HANGCTL_OBSERVATION_STATE" "$HANGCTL_QMP_MS" "$incident" || return 1
  fi
  local decision="final=$HANGCTL_OBSERVATION_STATE previous=$previous verdict=$verdict reason=$HANGCTL_REASON"
  decision+=" qmp_rc=$rc qmp_ms=$HANGCTL_QMP_MS failures=$HANGCTL_FAILURES qmp_age=$HANGCTL_QMP_AGE stopped_age=$HANGCTL_STOPPED_AGE"
  decision+=" window=$HANGCTL_EFFECTIVE_WINDOW confirmations=$HANGCTL_CONFIRMATIONS qga=$HANGCTL_QGA_STATE cpu=$HANGCTL_CPU_STATE"
  decision+=" net_state=$HANGCTL_NET_STATE disk_state=$HANGCTL_DISK_STATE shared=$HANGCTL_SHARED_STATE worker=$HANGCTL_WORKER_STATE"
  hangctl_log_event detect vm.decision ok "$vm" "$incident" '' "$decision $HANGCTL_POLICY_DETAIL $HANGCTL_DIAGNOSTIC_DETAIL" || return 1

  if [[ "$HANGCTL_OBSERVATION_STATE" == HANG_CONFIRMED && "$do_action" == 1 &&
        ( "$verdict" == ALLOW || "$HANGCTL_DRY_RUN" == 1 ) ]]; then
    if [[ "$verdict" == ALLOW ]] && declare -F hangctl_record_diagnostic >/dev/null; then
      hangctl_record_diagnostic "$vm" "$identity" ACTION_STARTED "$HANGCTL_QMP_MS" "$incident" || return 1
    fi
    hangctl_action_handle_confirmed_vm "$vm" "$HANGCTL_REASON" "${dom%% *}" \
      "$HANGCTL_STOPPED_AGE" "$status" "$identity" "$incident" || action_rc=$?
    if [[ "$HANGCTL_ACTION_RESULT" == stopped || "$HANGCTL_ACTION_RESULT" == stop_unconfirmed ]]; then
      local file="$HANGCTL_STATE_DIR/$vm.recovery"
      local boot old ts recorded prior
      read -r boot old ts recorded prior < "$file" || return 1
      [[ "$old" == "$identity" && "$recorded" == "$incident" && "$prior" == pending ]] || return 1
      hangctl_atomic_record "$file" "$boot" "$old" "$ts" "$recorded" "$HANGCTL_ACTION_RESULT" || return 1
      hangctl_clear_liveness "$vm"
    fi
  fi
  return "$action_rc"
}
