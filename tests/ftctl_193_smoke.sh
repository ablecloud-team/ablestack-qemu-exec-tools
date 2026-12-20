#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.."
source lib/ftctl/xcolo.sh
declare -A fields=([xcolo_pending_reason]=xcolo_primary_guest_health_pending:qga_stabilizing
  [xcolo_failback_policy]=block-ft-live-cutback [xcolo_failback_stage]=reprotect
  [xcolo_handshake_command_state]=accepted [xcolo_overlay_generation]=protect-v-next
  [xcolo_failback_from_generation]=protect-v-old [secondary_vm_name]=peer)
ftctl_state_get() { echo "${fields[$2]-}"; }
ftctl_log_event() { :; }
ftctl_xcolo_mark_runtime_steady_ok() { marked=1; }
ftctl_xcolo_failback_pair_is_mirroring() { return 0; }
ftctl_xcolo_validate_pair_runtime() { calls=$((calls+1)); return "$answer"; }
sleep() {
  case "$scenario" in
    stable) answer=0 ;;
    replaced) fields[xcolo_overlay_generation]=protect-v-other ;;
  esac
}
run_case() {
  scenario=$1 calls=0 marked=0 answer=$2 status=0
  ftctl_xcolo_wait_live_cutback_validation v peer protect-v-next || status=$?
  [[ $status == "$3" && $calls == "$4" && $marked == "$5" ]]
}
run_case stable 10 0 2 1
run_case hard 1 1 1 0
run_case timeout 10 10 25 0
fields[xcolo_pending_reason]=storage
run_case other 10 10 1 0
fields[xcolo_pending_reason]=primary_guest_health_pending:qga_transient_wait
run_case replaced 10 1 1 0
echo "PASS live failback bounded revalidation"
