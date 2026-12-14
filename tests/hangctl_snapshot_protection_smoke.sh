#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT
source "${ROOT_DIR}/lib/hangctl/common.sh"
source "${ROOT_DIR}/lib/hangctl/config.sh"
source "$ROOT_DIR/lib/hangctl/timeline.sh"
source "$ROOT_DIR/lib/hangctl/focus.sh"
source "$ROOT_DIR/lib/hangctl/liveness.sh"
hangctl_guest_still_stopped() { [[ "$RACE" != "resume_$HANGCTL_ACTION_PHASE" ]]; }
hangctl_sample_guest() { HANGCTL_GUEST_DETAIL=''; HANGCTL_CPU_STATE=IDLE; HANGCTL_QGA_STATE=SKIPPED; }
hangctl_shared_health() { HANGCTL_SHARED_STATE=OK; HANGCTL_SHARED_DETAIL=''; }
source "${ROOT_DIR}/lib/hangctl/state_cache.sh"
source "${ROOT_DIR}/lib/hangctl/detect.sh"
source "${ROOT_DIR}/lib/hangctl/actions.sh"
source "${ROOT_DIR}/lib/hangctl/libvirt_wrap.sh"
# Load the real detector without executing the CLI or loading host libraries.
source <(sed -n '/^hangctl_detect_probe_maybe_act_one_vm() {/,/^cmd_scan() {/p' "${ROOT_DIR}/bin/ablestack_vm_hangctl.sh" | sed '$d')
hangctl_config_init_defaults
HANGCTL_OPERATION_ROOT="${TMP_DIR}/operations"
HANGCTL_STATE_DIR="${TMP_DIR}/state"
mkdir -p "${HANGCTL_STATE_DIR}"
HANGCTL_KILL_GRACE_SEC=0
LOG="${TMP_DIR}/log"
CALLS="${TMP_DIR}/calls"
hangctl_log_event() { printf '%s %s %s %s\n' "$2" "$3" "$4" "${7-}" >> "${LOG}"; }
hangctl_new_incident_id() { echo test-incident; }
hangctl_ftctl_guard_should_skip_action() { [[ "${FTCTL}" == 1 ]]; }
hangctl_qemu_identity() { [[ "${IDENTITY_FAIL}" == 0 ]] || return 1; echo "${IDENTITY}"; }
hangctl_storage_guard_vm_volumes() { echo storage >> "${CALLS}"; }
hangctl_sample_activity() {
  HANGCTL_NET_STATE=NO_PROGRESS
  HANGCTL_DISK_STATE=NO_PROGRESS
  HANGCTL_DISK_AUX=0
  HANGCTL_ACTIVITY_DETAIL=''
}
hangctl_liveness_authorize() {
  if [[ "$RACE" == "lease_$3" ]]; then
    echo pending > "$HANGCTL_OPERATION_ROOT/$HANGCTL_OPERATION_LOCK_UUID/late"
  elif [[ "$RACE" == "unlock_$3" ]]; then
    flock -u "$HANGCTL_OPERATION_LOCK_FD"
  fi
  [[ "$2" == "$IDENTITY" && "$3" != "$DENY_PHASE" && "$ALLOW" == 1 ]]
}
hangctl_clear_liveness() { echo reset >> "$CALLS"; }
hangctl_original_process_gone() { [[ "$GONE" == 1 ]]; }
hangctl_collect_evidence_pre_action() {
  echo evidence >> "${CALLS}"
  [[ "${RACE}" != before_dump ]] || DOM='paused (saving)'
  [[ "$RACE" != evidence_failure ]]
}
hangctl_collect_dump_pre_action() {
  echo dump >> "${CALLS}"
  [[ "${RACE}" != before_destroy ]] || DOM='paused (snapshot)'
  [[ "$RACE" != dump_timeout ]]
}
hangctl_probe_qmp_query_status() {
  printf -v "$2" '%s' "$QMP"
  printf -v "$3" '%s' "$QMP_RC"
  [[ "$RACE" != during_qmp ]] || JOB='Job type: Bounded'
}
hangctl_virsh() {
  local -n mock_out="$2" mock_err="$3" mock_rc="$4"
  mock_out=''; mock_err=''; mock_rc=0
  case "$*" in
    *domuuid*) mock_out="11111111-1111-1111-1111-111111111111" ;;
    *domjobinfo*) mock_out="${JOB}"; mock_rc="${JOB_RC}" ;;
    *domstate*) mock_out="${DOM}"; mock_rc="${DOM_RC}" ;;
    *destroy*)
      [[ "${!#}" == "${BASE_ID%%:*}" ]] || exit 1
      echo destroy >> "${CALLS}"; mock_rc="${DESTROY_RC}"
      case "${RACE}" in
        stopped) GONE=1; DOM='shut off' ;;
        after_destroy) QMP=unknown; QMP_RC=0 ;;
        before_term) DOM='paused (saving)' ;;
        pid_changed) IDENTITY="${BASE_ID%%:*}:9999:2" ;;
        recovered) DOM='running (booted)'; QMP=running; QMP_RC=0 ;;
      esac ;;
    *) echo "unexpected virsh: $*" >&2; exit 1 ;;
  esac
  return "${mock_rc}"
}
hangctl_signal_original_qemu() {
  [[ "$1" == "$IDENTITY" ]] || return 1
  case "$2" in
    TERM)
      echo TERM >> "$CALLS"
      [[ "$RACE" != before_kill ]] || DOM='paused (saving)'
      [[ "$RACE" != pid_after_term ]] || IDENTITY="${BASE_ID%%:*}:1234:2"
      [[ "$RACE" != ftctl_after_term ]] || FTCTL=1
      [[ "$RACE" != qmp_after_term ]] || { QMP=running; QMP_RC=0; }
      [[ "$RACE" != term_stopped ]] || { DOM='shut off'; GONE=1; } ;;
    KILL) echo KILL >> "$CALLS"; DOM='shut off'; GONE=1 ;;
    *) exit 1 ;;
  esac
}
# libvirt writes PID files without a newline on the deployed hosts.
printf 1234 > "${TMP_DIR}/pid"
[[ "$(hangctl_read_pidfile "${TMP_DIR}/pid")" == 1234 ]]
printf '1234\n' > "${TMP_DIR}/pid"
[[ "$(hangctl_read_pidfile "${TMP_DIR}/pid")" == 1234 ]]
printf '1234\n9999' > "${TMP_DIR}/pid"
if hangctl_read_pidfile "${TMP_DIR}/pid"; then exit 1; fi
printf 0 > "${TMP_DIR}/pid"
if hangctl_read_pidfile "${TMP_DIR}/pid"; then exit 1; fi

reset_case() {
  DOM='paused (user)'; DOM_RC=0; JOB='Job type: None'; JOB_RC=0
  QMP=''; QMP_RC=143; FTCTL=0; BASE_ID=11111111-1111-1111-1111-111111111111:1234:1; IDENTITY="$BASE_ID"; IDENTITY_FAIL=0
  ALLOW=1; GONE=0; HANGCTL_DUMP_ENABLE=1; HANGCTL_DUMP_MODE=live; DENY_PHASE=none
  DESTROY_RC=143; RACE=''; HANGCTL_DRY_RUN=0
  hangctl_state_reset_vm test-vm
  : > "${LOG}"; : > "${CALLS}"
}
fail() { echo "FAIL: $*" >&2; cat "${LOG}" "${CALLS}" >&2; exit 1; }
assert_absent() { ! grep -Eq "$1" "${CALLS}" || fail "unexpected $1"; }
assert_present() { grep -Eq "$1" "${CALLS}" || fail "missing $1"; }
seed_suspect() {
  hangctl_state__write_kv_all "$(hangctl_state__path test-vm)" operation_state=NONE "first_suspect_ts=$(($(date +%s)-4000))"
}
run_detector() { hangctl_detect_probe_maybe_act_one_vm test-vm 1; }
run_action() { hangctl_action_handle_confirmed_vm test-vm qmp_no_response running 4000 '' "$BASE_ID"; }
running_case() { reset_case; DOM='running (booted)'; DESTROY_RC=1; }
expect_unconfirmed() {
  if run_action; then fail 'unverified action succeeded'; fi
  grep -q 'incident.end fail.*result=stop_unconfirmed' "$LOG" || fail 'missing unconfirmed result'
}

for reason in saving snapshot restoring dump migration in-migration post-copy 'post-copy failed'; do
  for rc in 0 1 124 137 143; do
    reset_case; seed_suspect; DOM="paused (${reason})"; JOB_RC="${rc}"
    [[ "${rc}" == 0 ]] || JOB=''
    run_detector; assert_absent 'storage|evidence|dump|destroy|TERM|KILL'
    grep -q 'vm.operation_guard.*defer_ACTIVE' "${LOG}" || fail "unprotected ${reason}/${rc}"
    run_action; assert_absent 'storage|evidence|dump|destroy|TERM|KILL'
  done
done
for rc in 0 1 124 137 143; do
  reset_case; seed_suspect; JOB=''; JOB_RC="${rc}"
  run_detector; assert_absent 'dump|destroy|TERM|KILL'
  grep -q 'defer_UNKNOWN' "${LOG}" || fail "unknown job ${rc}"
done
for job in 'Job type: nonsense' 'Job type: Completed' $'Job type: Bounded\nOperation: Backup' $'Job type: Unbounded\nOperation: Migration Out' $'Job type: None\nOperation: Snapshot'; do
  reset_case; seed_suspect; JOB="${job}"
  run_detector; assert_absent 'dump|destroy|TERM|KILL'
done
reset_case; seed_suspect; DOM_RC=143; run_detector; assert_absent 'dump|destroy|TERM|KILL'
reset_case; seed_suspect; DOM='running (from snapshot)'; QMP=running; QMP_RC=0
run_detector; assert_absent 'dump|destroy|TERM|KILL'
grep -q 'vm.heartbeat' "${LOG}" || fail 'historical snapshot treated as active'

# No pre-operation age (including old on-disk cache) is inherited after protection.
reset_case; seed_suspect; DOM='paused (saving)'; run_detector
DOM='paused (user)'; run_detector; assert_absent 'dump|destroy|TERM|KILL'
[[ "$(hangctl_state_suspect_duration test-vm)" -lt 5 ]] || fail 'timer not reset'
reset_case
hangctl_state__write_kv_all "$(hangctl_state__path test-vm)" last_change_ts=1
run_detector; assert_absent 'dump|destroy|TERM|KILL'
reset_case; seed_suspect; QMP=running; QMP_RC=0; DOM='running (booted)'
run_detector; DOM='paused (user)'; run_detector; assert_absent 'dump|destroy|TERM|KILL'

# Persistent unknown status escalates a warning, never an action.
reset_case; JOB=''; run_detector
hangctl_state__write_kv_all "$(hangctl_state__path test-vm)" "operation_started_ts=$(($(date +%s)-4000))"
run_detector; assert_absent 'dump|destroy|TERM|KILL'
grep -q 'vm.operation_guard warn.*attention_required=1' "${LOG}" || fail 'missing unknown warning'

# Exercise admission with the real protection checks even if the detector
# already passed or its decision is stale.
for state in 'paused (user)' 'paused (disk error)' 'paused (unknown)' 'blocked' ''; do
  reset_case; DOM="$state"; run_action
  assert_absent 'storage|evidence|dump|destroy|TERM|KILL'
done
running_case; HANGCTL_DRY_RUN=1; run_action; assert_absent 'storage|evidence|dump|destroy|TERM|KILL'
grep -q 'result=dry_run.*reason=qmp_no_response.*planned_action=destroy' "$LOG" || fail 'dry-run details'
running_case; FTCTL=1; run_action; assert_absent 'storage|dump|destroy|TERM|KILL'
running_case; IDENTITY_FAIL=1; run_action; assert_absent 'storage|dump|destroy|TERM|KILL'
running_case; HANGCTL_DUMP_MODE=crash; run_action; assert_absent 'storage|dump|destroy|TERM|KILL'
running_case; ALLOW=0; run_action; assert_absent 'storage|evidence|dump|destroy|TERM|KILL'
running_case; QMP_RC=1; run_action; assert_absent 'storage|dump|destroy|TERM|KILL'
running_case; QMP_RC=0; QMP=unknown; run_action; assert_absent 'storage|dump|destroy|TERM|KILL'
running_case; RACE=during_qmp; run_action; assert_absent 'storage|dump|destroy|TERM|KILL'
for race in before_dump evidence_failure before_destroy dump_timeout before_term pid_changed recovered after_destroy before_kill pid_after_term ftctl_after_term qmp_after_term; do
  running_case; RACE="$race"
  case "$race" in
    before_dump|evidence_failure) run_action; assert_present '^evidence$'; assert_absent 'dump|destroy|TERM|KILL' ;;
    before_destroy|dump_timeout) run_action; assert_present '^dump$'; assert_absent 'destroy|TERM|KILL' ;;
    before_term|pid_changed|recovered|after_destroy) expect_unconfirmed; assert_present '^destroy$'; assert_absent 'TERM|KILL' ;;
    *) expect_unconfirmed; assert_present '^TERM$'; assert_absent KILL ;;
  esac
done
# Renewed guest activity at *any* boundary must veto the next mutation.
for phase in pre_action dump destroy term kill; do
  running_case; DENY_PHASE="$phase"
  case "$phase" in
    pre_action) run_action; assert_absent 'evidence|dump|destroy|TERM|KILL' ;;
    dump) run_action; assert_present evidence; assert_absent 'dump|destroy|TERM|KILL' ;;
    destroy) run_action; assert_present '^dump$'; assert_absent 'destroy|TERM|KILL' ;;
    term) expect_unconfirmed; assert_present destroy; assert_absent 'TERM|KILL' ;;
    kill) expect_unconfirmed; assert_present TERM; assert_absent KILL ;;
  esac
  assert_present reset
  grep -q "phase=$phase verdict=DEFER" "$LOG" || fail "missing defer at $phase"
done
# Even a positive liveness result cannot outlive its lock or a new lease.
for change in lease unlock resume; do
  for phase in pre_action dump destroy term kill; do
    running_case; RACE="${change}_$phase"
    case "$phase" in
      pre_action) run_action; assert_absent 'evidence|dump|destroy|TERM|KILL' ;;
      dump) run_action; assert_present evidence; assert_absent 'dump|destroy|TERM|KILL' ;;
      destroy) run_action; assert_present '^dump$'; assert_absent 'destroy|TERM|KILL' ;;
      term) expect_unconfirmed; assert_present destroy; assert_absent 'TERM|KILL' ;;
      kill) expect_unconfirmed; assert_present TERM; assert_absent KILL ;;
    esac
    expected_reason=operation_lock_unverified
    [[ "$change" != resume ]] || expected_reason=execution_recheck_failed
    grep -q "phase=$phase verdict=DEFER reason=$expected_reason" "$LOG" || fail "missing $RACE veto"
    rm -f -- "$HANGCTL_OPERATION_ROOT/${BASE_ID%%:*}/late"
  done
done
for rc in 124 137 143; do
  running_case; DESTROY_RC="$rc"; expect_unconfirmed
  assert_present '^destroy$'; assert_absent 'TERM|KILL'
  grep -q 'reason=destroy_timeout' "$LOG" || fail 'destroy timeout not deferred'
done
running_case; run_action
[[ "$(cat "$CALLS")" == $'evidence\ndump\ndestroy\nTERM\nKILL' ]] || fail 'unexpected escalation order'
grep -q 'incident.end ok.*result=stopped' "$LOG" || fail 'stop verification'
running_case; RACE=term_stopped; run_action; assert_present TERM; assert_absent KILL
running_case; DESTROY_RC=0; RACE=stopped; HANGCTL_DUMP_ENABLE=0; run_action
assert_present destroy; assert_absent 'dump|TERM|KILL|storage'
running_case; DESTROY_RC=0; expect_unconfirmed; assert_absent 'TERM|KILL'
running_case; unset -f hangctl_guest_still_stopped
run_action; assert_absent 'storage|evidence|dump|destroy|TERM|KILL'
hangctl_guest_still_stopped() { return 0; }
running_case; unset -f hangctl_liveness_authorize
run_action; assert_absent 'storage|evidence|dump|destroy|TERM|KILL'
printf 'hangctl snapshot protection and action gate smoke: ok\n'
