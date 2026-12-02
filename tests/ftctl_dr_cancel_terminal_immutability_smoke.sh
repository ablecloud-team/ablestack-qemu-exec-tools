#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

FTCTL_RUN_DIR="${tmp}/run"
FTCTL_STATE_DIR="${tmp}/state"
export FTCTL_RUN_DIR FTCTL_STATE_DIR

# Match the production loader order so runtime state reads exercise the real
# key-value parser instead of silently falling back to empty values.
source "${ROOT}/lib/ftctl/state.sh"
source "${ROOT}/lib/ftctl/dr_runtime.sh"

ftctl_ensure_dir() { mkdir -p "${1-}"; }
ftctl_now_iso8601() { printf '2026-08-26T18:30:00+09:00\n'; }
ftctl_dr_runtime_require_plan() { return 0; }
ftctl_dr_runtime_require_run() { return 0; }
ftctl__json_escape() {
  python3 -c 'import json,sys; print(json.dumps(sys.argv[1])[1:-1])' "${1-}"
}
ftctl_dr_scheduler_control_action() {
  printf 'unexpected\n' > "${tmp}/scheduler-called"
  return 1
}

plan='plan-terminal'
run='run-terminal'
ftctl_dr_runtime_ensure_plan_dirs "${plan}"
run_path="$(ftctl_dr_runtime_run_path "${plan}" "${run}")"
cat > "${run_path}" <<'EOF'
plan=plan-terminal
run=run-terminal
state=READY
step=full-resync-completed
progress=100
terminal_source=ENGINE_TERMINAL
terminal_authoritative=true
runtime_endpoints_drained=true
transfer_activity_state=IDLE
latest_completed_cycle_sequence=75
EOF
cp "${run_path}" "${tmp}/before.state"

output="$(ftctl_dr_runtime_cancel "${plan}" "${run}" 0 1)"

grep -q '"result":"already_terminal"' <<<"${output}"
grep -q '"state":"READY"' <<<"${output}"
grep -q '"terminal_authoritative":true' <<<"${output}"
cmp -s "${tmp}/before.state" "${run_path}"
[[ ! -e "${tmp}/scheduler-called" ]]

# A scheduler started by the same Run used to overwrite its terminal with a
# later incremental. Repair only the durable, correlated full-reseed evidence.
plan_dir="$(ftctl_dr_runtime_plan_dir "${plan}")"
mkdir -p "${plan_dir}/scheduler"
cat > "${plan_dir}/scheduler/sequence.state" <<'EOF'
requested_cycle_owner_run=run-terminal
requested_cycle_state=COMPLETED
requested_cycle_mode=FULL_RESEED
requested_cycle_sequence=75
EOF
printf '%s\n' '{"planUuid":"plan-terminal","runUuid":"run-terminal"}' > "${tmp}/manifest.json"
printf '%s\n' '{"planUuid":"plan-terminal","runUuid":"run-terminal","sequence":75,"cycleToken":"plan-terminal:75","requestedMode":"FULL_SEED","cycleCommitState":"LOCAL_DURABLE","state":"TARGET_READY","targetDurableAt":"2026-08-26T18:30:00+09:00"}' > "${tmp}/checkpoint.json"
jq -nc --arg manifest "${tmp}/manifest.json" --arg checkpoint "${tmp}/checkpoint.json" \
  '{planUuid:"plan-terminal",runUuid:"run-terminal",checkpointSequence:75,cycleType:"full-reseed",state:"TARGET_READY",manifest:$manifest,checkpoint:$checkpoint}' \
  > "${plan_dir}/restore-points.jsonl"
ftctl_dr_runtime_path_set "${run_path}" "step=incremental-transfer" "checkpoint_sequence=76"
ftctl_dr_runtime_restore_completed_cycle_projection "${plan}" different-run "${run_path}"
grep -qx 'step=incremental-transfer' "${run_path}"
ftctl_dr_runtime_restore_completed_cycle_projection "${plan}" "${run}" "${run_path}"
grep -qx 'step=full-resync-completed' "${run_path}"
grep -qx 'checkpoint_sequence=75' "${run_path}"
# The failback worker may still be unwinding when an early cancel drains its
# endpoints, before it has populated failback_session_id in the run state.
run="run-failback-canceled"
run_path="$(ftctl_dr_runtime_run_path "${plan}" "${run}")"
session_path="$(ftctl_dr_runtime_failback_session_path "${plan}" "${run}")"
mkdir -p "$(dirname "${session_path}")"
: > "${run_path}"
ftctl_dr_runtime_path_set "${run_path}" "plan=${plan}" "run=${run}" "action=dr-cancel" "state=ERROR" "accepted=false" "error_code=DR_FAILBACK_REVERSE_SYNC_FAILED" \
  "control_request_run_uuid=${run}" "terminal_authoritative=true" "runtime_endpoints_drained=true" "transfer_activity_state=CANCELED"
jq -nc --arg plan "${plan}" --arg run "${run}" '{planUuid:$plan,runUuid:$run,sessionId:($plan + ":" + $run)}' > "${session_path}"
ftctl_dr_scheduler_request_and_wait() { printf '5\n'; }
ftctl_dr_runtime_emit_state_json() { printf '{}\n'; }
ftctl_log_event() { :; }
if ftctl_dr_runtime_failback_abort "${plan}" "${run}" wrong-session prepare POWERED_ON POWERED_OFF 1; then
  echo 'Mismatch must not recover the canceled failback session' >&2
  exit 1
fi
ftctl_dr_runtime_failback_abort "${plan}" "${run}" "${plan}:${run}" prepare POWERED_ON POWERED_OFF 1
grep -Fx "failback_session_id=${plan}:${run}" "${run_path}"
grep -Fx 'rollback_state=FENCED' "${run_path}"
grep -Fx 'state=CANCELED' "${run_path}"
grep -Fx 'accepted=true' "${run_path}"
grep -Fx 'error_code=' "${run_path}"

echo 'ftctl DR cancel terminal immutability smoke: PASS'
