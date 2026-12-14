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

hangctl_new_incident_id() {
  # Example: 20260213-205012-acde12
  local ts rid
  ts="$(date +"%Y%m%d-%H%M%S")"
  rid="$(hangctl_rand_id)"
  echo "${ts}-${rid}"
}

hangctl_read_pidfile() {
  local pid_text
  pid_text="$(cat -- "${1}")" || return 1
  [[ "${pid_text}" =~ ^[1-9][0-9]*$ ]] || return 1
  printf '%s' "${pid_text}"
}

# Read libvirt's PID file, then bind it to the domain UUID and process start
# time. Never select kill targets with an unanchored pgrep name expression.
hangctl_qemu_identity() {
  local vm="${1}" uuid_out='' uuid_err='' uuid_rc=0 pid proc_stat exe i
  [[ "${vm}" =~ ^[a-zA-Z0-9_.:-]+$ ]] || return 1
  LC_ALL=C hangctl_virsh "${HANGCTL_VIRSH_TIMEOUT_SEC}" uuid_out uuid_err uuid_rc -- \
    -c qemu:///system domuuid "${vm}" || true
  [[ "${uuid_rc}" == 0 && "${uuid_out}" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] || return 1
  # libvirt pidfiles may have no trailing newline (read would return 1).
  pid="$(hangctl_read_pidfile "/run/libvirt/qemu/${vm}.pid")" || return 1
  [[ "${pid}" =~ ^[1-9][0-9]*$ ]] || return 1
  exe="$(readlink "/proc/${pid}/exe")" || return 1
  [[ "${exe##*/}" == qemu* ]] || return 1
  local -a argv=() fields=()
  mapfile -d '' -t argv < "/proc/${pid}/cmdline" || return 1
  local matched=0
  for ((i=0; i+1<${#argv[@]}; i++)); do
    if [[ "${argv[i]}" == -uuid && "${argv[i+1],,}" == "${uuid_out,,}" ]]; then
      matched=1; break
    fi
  done
  [[ "${matched}" == 1 ]] || return 1
  proc_stat="$(cat "/proc/${pid}/stat")" || return 1
  # Strip pid and (comm); starttime is field 22, index 19 after those fields.
  read -r -a fields <<< "${proc_stat##*) }"
  [[ "${fields[19]-}" =~ ^[0-9]+$ ]] || return 1
  printf '%s:%s:%s' "${uuid_out,,}" "${pid}" "${fields[19]}"
}

# Verify that the authorization still belongs to the admission lock's VM.
hangctl_action_check_protection() {
  local vm="$1" expected="$2" observed=UNKNOWN detail='' domain='' guard_reason='' guard_detail=''
  local actual protection
  HANGCTL_GATE_REASON=operation_unknown
  hangctl_probe_operation "$vm" observed detail domain || return 1
  if [[ "$observed" != NONE ]]; then
    HANGCTL_GATE_REASON="operation_${observed:-UNKNOWN}"
    hangctl_state_observe_operation "$vm" "${observed:-UNKNOWN}" || true
    return 1
  fi
  protection="$(hangctl_classify_protection "$domain")" || return 1
  if [[ "$protection" != NONE ]]; then
    HANGCTL_GATE_REASON="domain_${protection:-UNKNOWN}"
    hangctl_state_observe_operation "$vm" ACTIVE || true
    return 1
  fi
  HANGCTL_GATE_REASON=operation_lock_unverified
  hangctl_operation_lock_valid "${expected%%:*}" || return 1
  HANGCTL_GATE_REASON=identity_changed
  actual="$(hangctl_qemu_identity "$vm")" || return 1
  [[ "$actual" == "$expected" ]] || return 1
  if hangctl_ftctl_guard_should_skip_action "$vm" action_gate guard_reason guard_detail; then
    HANGCTL_GATE_REASON=ftctl_protected
    return 1
  elif [[ $? != 1 ]]; then
    HANGCTL_GATE_REASON=ftctl_unknown
    return 1
  fi
}

# Only a successful destroy authorization creates a new durable claim. Roll
# that exact claim back when this gate failed before the caller could dispatch
# virsh. An old, malformed or possibly dispatched claim must remain in place.
hangctl_release_unsent_claim() (
  local vm="$1" incident="$2" expected="$3" boot old stamp recorded outcome extra fd tail
  local file="$HANGCTL_STATE_DIR/$vm.recovery"
  [[ "$vm" =~ ^[a-zA-Z0-9_.:-]+$ && -f "$file" && ! -L "$file" ]] || return 1
  exec {fd}<"$file" || return 1
  read -r boot old stamp recorded outcome extra <&"$fd" || return 1
  if IFS= read -r tail <&"$fd" || [[ -n "$tail" ]]; then return 1; fi
  [[ -n "$boot" && "$boot" == "${HANGCTL_BOOT_ID:-}" && "$old" == "$expected" &&
     "$stamp" =~ ^[1-9][0-9]{0,11}$ && "$recorded" == "$incident" && "$outcome" == pending &&
     -z "$extra" && "/proc/$BASHPID/fd/$fd" -ef "$file" ]] || return 1
  [[ "${HANGCTL_DECISION_SEC:-}" =~ ^[1-9][0-9]{0,11}$ ]] && (( stamp >= HANGCTL_DECISION_SEC )) || return 1
  rm -- "$file"
)

hangctl_action_final_admission() {
  local vm="$1" identity="$2"
  if [[ "${HANGCTL_WORKER_REQUIRED:-0}" == 1 ]]; then
    # QGA and storage probes may have spanned a Lease renewal or a drain.
    HANGCTL_GATE_REASON=worker_revalidation
    [[ "${HANGCTL_WORKER_STATE:-}" == STALE ]] || return 1
    local HANGCTL_WORKER_RECHECK_ID="${HANGCTL_WORKER_SAMPLE_ID:-}"
    hangctl_sample_worker "$vm" "$identity" || return 1
    [[ "$HANGCTL_WORKER_STATE" == STALE ]] || return 1
  fi
  HANGCTL_GATE_REASON=operation_lock_unverified
  hangctl_operation_lock_valid "${identity%%:*}" || return 1
  HANGCTL_GATE_REASON=execution_recheck_failed
  declare -F hangctl_guest_still_stopped >/dev/null && hangctl_guest_still_stopped "$vm" "$identity"
}

hangctl_action_gate() {
  local vm="$1" incident="$2" phase="$3" expected="$4"
  local verdict=DEFER result=skip fresh_status='' fresh_rc='' observed_at=''
  local reserved=0 HANGCTL_WORKER_RECHECK_ID=''
  if [[ "${HANGCTL_WORKER_STATE:-}" == STALE ]]; then
    # shellcheck disable=SC2034 # Dynamically scoped to hangctl_sample_worker calls in this gate.
    HANGCTL_WORKER_RECHECK_ID="${HANGCTL_WORKER_SAMPLE_ID:-}"
  fi
  HANGCTL_ACTION_PHASE="$phase"
  HANGCTL_GATE_REASON=dry_run
  if [[ "${HANGCTL_DRY_RUN:-}" == 0 ]] && hangctl_action_check_protection "$vm" "$expected"; then
    hangctl_probe_qmp_query_status "$vm" fresh_status fresh_rc || true
    HANGCTL_GATE_REASON=qmp_unknown
    if [[ "$fresh_rc" == 0 && "$fresh_status" == running ]]; then
      HANGCTL_GATE_REASON=qmp_recovered
      hangctl_state_touch_heartbeat "$vm" || true
    elif [[ -z "$fresh_status" && "$fresh_rc" =~ ^(124|137|143)$ ]]; then
      # The QMP deadline itself may have spanned a new job or VM generation.
      if hangctl_action_check_protection "$vm" "$expected"; then
        HANGCTL_GATE_REASON=liveness_unconfirmed
        if declare -F hangctl_liveness_authorize >/dev/null &&
           hangctl_liveness_authorize "$vm" "$expected" "$phase"; then
          [[ "$phase" != destroy ]] || reserved=1
          if hangctl_action_final_admission "$vm" "$expected"; then
            verdict=ALLOW
            result=ok
            HANGCTL_GATE_REASON=confirmed_by_policy
          fi
        fi
      fi
    fi
  fi
  if ! read -r observed_at _ < /proc/uptime ||
     ! hangctl_log_event action action.gate "$result" "$vm" "$incident" '' \
       "phase=$phase verdict=$verdict reason=$HANGCTL_GATE_REASON identity=$expected observed_boottime=$observed_at qmp_rc=${fresh_rc:-unavailable}"; then
    verdict=DEFER
    HANGCTL_GATE_REASON=gate_log_failed
  fi
  [[ "$verdict" != ALLOW ]] || return 0
  if (( reserved )); then
    hangctl_release_unsent_claim "$vm" "$incident" "$expected" || true
  fi
  if declare -F hangctl_clear_liveness >/dev/null; then
    hangctl_clear_liveness "$vm" || true
  fi
  return 1
}

# Bind the signal to a process, not to a reusable numeric PID. A missing
# pidfd API, inaccessible procfs or a different generation disallows delivery.
hangctl_signal_original_qemu() {
  local expected="$1" sig="$2"
  [[ "${HANGCTL_DRY_RUN:-}" == 0 ]] || return 1
  python3 - "$expected" "$sig" <<'PY'
import os
import signal
import sys

uuid, pid, started = sys.argv[1].split(':')
try:
    fd = os.pidfd_open(int(pid))
    with open(f'/proc/{pid}/stat', 'rb') as stat:
        current = stat.read().rsplit(b') ', 1)[1].split()[19]
    if current != started.encode():
        sys.exit(1)
    with open(f'/proc/{pid}/cmdline', 'rb') as args:
        argv = args.read().split(b'\0')
    if (not os.path.basename(os.readlink(f'/proc/{pid}/exe')).startswith('qemu')
            or argv[argv.index(b'-uuid') + 1].lower() != uuid.encode()):
        sys.exit(1)
    signal.pidfd_send_signal(fd, {'TERM': signal.SIGTERM, 'KILL': signal.SIGKILL}[sys.argv[2]])
except (AttributeError, OSError, ValueError, IndexError, KeyError):
    sys.exit(1)
PY
}

hangctl_kill_escalation() {
  local vm="$1" incident="$2" expected="$3" pid sig event
  pid="${expected#*:}"
  pid="${pid%%:*}"
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  for sig in TERM KILL; do
    event=action.kill.term
    [[ "$sig" == TERM ]] || event=action.kill.k9
    hangctl_action_gate "$vm" "$incident" "${sig,,}" "$expected" || return 1
    if ! hangctl_signal_original_qemu "$expected" "$sig"; then
      HANGCTL_GATE_REASON=delivery_failed
      hangctl_log_event action "$event" fail "$vm" "$incident" '' "identity=$expected pids=$pid"
      return 1
    fi
    hangctl_log_event action "$event" ok "$vm" "$incident" '' "identity=$expected pids=$pid"
    if [[ "$sig" == TERM ]]; then
      sleep "${HANGCTL_KILL_GRACE_SEC}" || return 1
      if hangctl_original_process_gone "$expected"; then return 0; fi
    fi
  done
}

# Return true only for a missing PID or a proven different generation. A
# readable procfs and a complete process start time are required as evidence.
hangctl_original_process_gone() {
  local expected="$1" pid started proc_stat
  local -a fields=()
  pid="${expected#*:}"
  pid="${pid%%:*}"
  started="${expected##*:}"
  [[ "$pid" =~ ^[1-9][0-9]*$ && "$started" =~ ^[0-9]+$ && -r /proc/self/stat ]] || return 1
  if [[ ! -d "/proc/$pid" ]]; then
    return 0
  fi
  proc_stat="$(cat "/proc/$pid/stat" 2>/dev/null)" || return 1
  read -r -a fields <<< "${proc_stat##*) }"
  [[ "${fields[19]-}" =~ ^[0-9]+$ && "${fields[19]}" != "$started" ]]
}

# Some libvirt drivers only emit the generic lookup error. Verify that the
# name and UUID are both absent from a complete successful inventory.
hangctl_transient_domain_gone() {
  local vm="$1" uuid="$2" err="$3" inventory='' list_err='' list_rc='' uuids=''
  [[ "$err" == *"Domain not found: no domain with matching uuid '$uuid'"* ||
     "$err" == *"Domain not found: no domain with matching name '$uuid'"* ||
     "$err" == "error: failed to get domain '$uuid'" ]] || return 1
  LC_ALL=C hangctl_virsh "${HANGCTL_VERIFY_TIMEOUT_SEC}" inventory list_err list_rc -- \
    -c qemu:///system list --all || return 1
  [[ "$list_rc" == 0 && -z "$list_err" ]] || return 1
  local count
  count="$(awk -v vm="$vm" '
    NR == 1 { header = ($1 == "Id" && $2 == "Name" && $3 == "State"); next }
    NR == 2 { separator = ($0 ~ /^-+$/); next }
    NF { if (NF < 3 || $2 == vm) conflict = 1; domains++ }
    END { if (!header || !separator || conflict) exit 1; print domains+0 }
  ' <<< "$inventory")" || return 1
  LC_ALL=C hangctl_virsh "${HANGCTL_VERIFY_TIMEOUT_SEC}" uuids list_err list_rc -- \
    -c qemu:///system list --all --uuid || return 1
  [[ "$list_rc" == 0 && -z "$list_err" ]] || return 1
  local item seen=0
  while read -r item; do
    [[ -n "$item" ]] || continue
    [[ "$item" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] || return 1
    [[ "${item,,}" != "$uuid" ]] || return 1
    seen=$((seen + 1))
  done <<< "$uuids"
  [[ "$seen" == "$count" ]]
}

hangctl_verify_vm_stopped() {
  local vm="$1" incident="$2" expected="${3-}"
  local uuid="${expected%%:*}"
  local out='' err='' rc='' result=fail note=identity_unknown
  HANGCTL_ACTION_RESULT=stop_unconfirmed
  if [[ "$uuid" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] &&
     [[ "$expected" == "$uuid":*:* ]]; then
    note=process_present_or_unknown
    if hangctl_original_process_gone "$expected"; then
      LC_ALL=C hangctl_virsh "${HANGCTL_VERIFY_TIMEOUT_SEC}" out err rc -- \
        -c qemu:///system domstate "$uuid" || true
      note=domstate_unknown
      if [[ "$rc" == 0 && "$out" == 'shut off' && -z "$err" ]]; then
        result=ok
        note=domain_shut_off
      elif [[ "$rc" == 1 && -z "$out" ]] && hangctl_transient_domain_gone "$vm" "$uuid" "$err"; then
        result=ok
        note=transient_domain_gone
      fi
    fi
  fi
  if [[ "$result" == ok ]]; then
    HANGCTL_ACTION_RESULT=stopped
  fi
  hangctl_log_event verify verify.domstate "$result" "$vm" "$incident" "$rc" \
    "note=$note identity=$expected result=$HANGCTL_ACTION_RESULT service_recovery=unverified"
  [[ "$result" == ok ]]
}

hangctl_action_handle_confirmed_vm() {
  local vm="$1"
  shift
  HANGCTL_ACTION_RESULT=deferred
  HANGCTL_ACTION_PHASE=admission
  HANGCTL_ACTION_INCIDENT="${6-}"
  # Preserve the outcome for the detector already holding the VM lock.
  if [[ "${HANGCTL_OPERATION_LOCK_OWNER:-}" == "$BASHPID" && -n "${HANGCTL_OPERATION_LOCK_FD:-}" ]]; then
    hangctl_action_handle_confirmed_vm_guarded "$vm" "$@"
  else
    hangctl_with_operation_lock "$vm" hangctl_action_handle_confirmed_vm_guarded "$@"
  fi
}

hangctl_action_handle_confirmed_vm_guarded() {
  local vm="$1" reason="$2" domstate="$3" stuck_sec="$4" qmp_status="$5"
  local expected="${6-}" incident="${7-}" end_reason=''
  HANGCTL_ACTION_RESULT=deferred
  HANGCTL_ACTION_PHASE=pre_action
  [[ -n "$incident" ]] || incident="$(hangctl_new_incident_id)" || return 1
  HANGCTL_ACTION_INCIDENT="$incident"
  if [[ "${HANGCTL_DRY_RUN:-}" != 0 ]]; then
    HANGCTL_ACTION_RESULT=dry_run
    hangctl_log_event action incident.end ok "$vm" "$incident" '' \
      "result=dry_run reason=$reason planned_action=destroy"
    return 0
  fi

  if ! hangctl_action_gate "$vm" "$incident" pre_action "$expected"; then
    end_reason=$HANGCTL_GATE_REASON
  else
    hangctl_log_event action incident.start ok "$vm" "$incident" '' \
      "reason=$reason domstate=$domstate stuck_sec=$stuck_sec qmp_status=$qmp_status identity=$expected" || return 1
    # Liveness evidence never authorizes host-wide NFS or multipath changes.
    hangctl_log_event storage storage.guard skip "$vm" "$incident" '' 'reason=no_storage_authority'
    if ! hangctl_collect_evidence_pre_action "$vm" "$incident" "$reason" "$domstate" "$stuck_sec" "$qmp_status"; then
      end_reason=evidence_failed
    elif ! hangctl_action_live_dump "$vm" "$incident" "$expected"; then
      end_reason=$HANGCTL_GATE_REASON
    else
      hangctl_action_destroy "$vm" "$incident" "$expected"
      return $?
    fi
  fi
  hangctl_log_event action incident.end skip "$vm" "$incident" '' \
    "result=deferred phase=$HANGCTL_ACTION_PHASE reason=$end_reason identity=$expected"
  return 0
}

hangctl_action_live_dump() {
  local vm="$1" incident="$2" expected="$3" dump_file='' digest='' dump_bytes=0
  [[ "${HANGCTL_DUMP_ENABLE:-}" != 0 ]] || return 0
  if [[ "${HANGCTL_DUMP_ENABLE:-}" != 1 ]]; then
    HANGCTL_GATE_REASON=dump_setting_unknown
    return 1
  fi
  HANGCTL_ACTION_PHASE=dump
  case "${HANGCTL_DUMP_MODE:-live}" in
    disabled|off|none) return 0 ;;
    live) ;;
    *) HANGCTL_GATE_REASON=dump_mode_unapproved; return 1 ;;
  esac
  hangctl_action_gate "$vm" "$incident" dump "$expected" || return 1
  if ! hangctl_collect_dump_pre_action "$vm" "$incident" dump_file digest dump_bytes "$expected"; then
    HANGCTL_GATE_REASON=dump_failed
    return 1
  fi
}

hangctl_action_destroy() {
  local vm="$1" incident="$2" expected="$3"
  local destroy_out='' destroy_err='' destroy_rc='' destroy_result end_reason=verify_failed
  if ! hangctl_action_gate "$vm" "$incident" destroy "$expected"; then
    hangctl_log_event action incident.end skip "$vm" "$incident" '' \
      "result=deferred phase=destroy reason=$HANGCTL_GATE_REASON identity=$expected"
    return 0
  fi
  # Use the locked UUID to avoid targeting a replacement with the same name.
  hangctl_virsh "${HANGCTL_VIRSH_TIMEOUT_SEC}" destroy_out destroy_err destroy_rc -- \
    -c qemu:///system destroy "${expected%%:*}" || true
  destroy_result="$(hangctl__result_from_rc "$destroy_rc")"
  hangctl_log_event action action.destroy "$destroy_result" "$vm" "$incident" "$destroy_rc" \
    "timeout_sec=$HANGCTL_VIRSH_TIMEOUT_SEC identity=$expected"
  HANGCTL_ACTION_RESULT=stop_unconfirmed
  if [[ "$destroy_result" == timeout ]]; then
    # A timed-out command may still be queued inside libvirt. Only a later
    # observation can close this incident; never escalate it to a signal.
    end_reason=destroy_timeout
  else
    if [[ "$destroy_result" == fail && "$destroy_rc" == 1 ]] &&
       ! hangctl_original_process_gone "$expected"; then
      if ! hangctl_kill_escalation "$vm" "$incident" "$expected"; then
        end_reason="signal_${HANGCTL_GATE_REASON:-failed}"
      fi
    fi
    if hangctl_verify_vm_stopped "$vm" "$incident" "$expected"; then
      hangctl_log_event action incident.end ok "$vm" "$incident" '' \
        "result=stopped phase=$HANGCTL_ACTION_PHASE identity=$expected service_recovery=unverified"
      return 0
    fi
  fi
  hangctl_log_event action incident.end fail "$vm" "$incident" '' \
    "result=stop_unconfirmed phase=$HANGCTL_ACTION_PHASE reason=$end_reason identity=$expected"
  return 1
}
