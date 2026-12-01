#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
worker=''
cleanup() {
  if [[ -n "$worker" ]]; then
    touch "$TMP/finish"
    wait "$worker" || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT
source "$ROOT/lib/ftctl/dr_scheduler.sh"

ftctl_dr_scheduler_profile_has_data_plane() { return 0; }
ftctl_dr_runtime_state_get_from_path() { printf ''; }
ftctl_ensure_dir() { mkdir -p "$1"; }
ftctl_dr_scheduler_dir() { printf '%s\n' "$TMP"; }
ftctl_dr_scheduler_session_uuid() { printf 'test-session\n'; }
ftctl_dr_scheduler_active_worker_valid() { return 1; }
ftctl_dr_scheduler_pid_alive() { return 1; }
ftctl_dr_scheduler_systemd_available() { return 1; }
ftctl_dr_scheduler_pid_path() { printf '%s/pid\n' "$TMP"; }
ftctl_dr_scheduler_log_path() { printf '%s/log\n' "$TMP"; }
ftctl_dr_scheduler_restore_points_path() { printf '%s/points\n' "$TMP"; }
ftctl_now_iso8601() { printf '2026-12-01T00:00:00Z\n'; }
ftctl_dr_scheduler_update_state() { return 0; }
ftctl_dr_scheduler_worker() {
  touch "$TMP/ready"
  while [[ ! -f "$TMP/finish" ]]; do sleep 0.1; done
}

touch "$TMP/profile"
exec 203>"$TMP/transition.lock"
flock -n 203
FTCTL_DR_TRANSITION_LOCK_HELD=1
ftctl_dr_scheduler_start 'test-plan' 'test-run' "$TMP/profile" "$TMP/state" "$TMP/status" false
worker="$(cat "$TMP/pid")"
for _ in $(seq 1 20); do
  [[ -f "$TMP/ready" ]] && break
  sleep 0.1
done
[[ -f "$TMP/ready" ]]
kill -0 "$worker"
# End the owner's operation while the detached worker remains alive.
exec 203>&-
flock -n "$TMP/transition.lock" true
kill -0 "$worker"
echo 'ftctl DR scheduler transition lock isolation smoke: PASS'

# A cleanup that lost its acknowledgement to a newer command must finish
# waiting promptly so it can close the transition lock.
ftctl_dr_scheduler_control_ack_path() { printf '%s/ack\n' "$TMP"; }
ftctl_dr_scheduler_control_generation() { printf '8\n'; }
ftctl_state_read_kv() { return 1; }
started="$SECONDS"
rc=0
ftctl_dr_scheduler_wait_for_ack 'test-plan' '7' 'RUNNING' '5' || rc=$?
[[ "$rc" == 21 && $((SECONDS - started)) -lt 3 ]]
echo 'ftctl DR scheduler superseded acknowledgement smoke: PASS'
