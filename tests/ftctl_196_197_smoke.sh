#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/.."
source lib/ftctl/xcolo.sh
declare -A fields=()
ftctl_state_get() { echo "${fields[$2]-}"; }
ftctl_state_set() { shift; for item in "$@"; do fields[${item%%=*}]=${item#*=}; done; }
ftctl_log_event() { :; }
ftctl_xcolo_primary_qemu_log_tail() { :; }
ftctl_now_iso8601() { echo "$clock"; }
ftctl_elapsed_since_iso() { echo "$((clock - ${1:-0}))"; }
sleep() { :; }
clock=100
FTCTL_DRY_RUN=0
FTCTL_PROFILE_PRIMARY_URI=a
FTCTL_PROFILE_SECONDARY_URI=b
ftctl_xcolo_sample_identity() { echo "$gen"; }
ftctl_xcolo_query_colo_mode() { printf -v "$3" %s primary; }
ftctl_xcolo_query_migrate_status() { printf -v "$3" %s colo; }
ftctl_xcolo_query_status_name() { printf -v "$3" %s "$live"; }
ftctl_virsh() {
  calls=$((calls+1))
  case "$scenario" in
    recover) if ((calls>1)); then return 0; fi ;;
    restart) gen=other ;;
    channel) printf -v "$3" %s 'agent is not connected'; printf -v "$4" %s 1; return 1 ;;
    timeout) printf -v "$4" %s 143; return 143 ;;
    panic) live=guest-panicked ;;
    stopped) live=shutdown ;;
    ok) return 0 ;;
  esac
  printf -v "$3" %s 'domain is not running'
  printf -v "$4" %s 1
  return 1
}
probe() {
  gen=g live=running calls=0 scenario=$1
  ftctl_xcolo_probe_primary a v answer key
  [[ "$answer/$calls" == "$2" ]]
}
gate() {
  code=0
  ftctl_xcolo_validate_primary_guest_health v "$answer" why "$key" || code=$?
  [[ "$code/${fields[xcolo_primary_guest_health_qga_success_count]}" == "$1" ]]
}
probe ok yes/1; gate 10/1
probe denied unobserved/5; gate 10/1
probe recover yes/2; gate 0/2
for mode in restart panic stopped timeout channel; do probe "$mode" no/1; gate 10/0; done
probe ok yes/1; gate 10/1
clock=192
probe denied unobserved/5; gate 10/0
clock=281
probe denied unobserved/5; gate 1/0
echo 'guest probe and health deadline PASS'

ftctl_xcolo_debug_dir() { echo /unused; }
ftctl_xcolo_compact_log_value() { echo "$1"; }
ftctl_xcolo_capture_live_runtime_topology_one() { :; }
ftctl_xcolo_capture_qemu_proc_args_pair() { :; }
ftctl_xcolo_analyze_runtime_topology_diff() { checked=1; }
ftctl_xcolo_pci_sample_valid() { [[ "$scenario" != mixed ]]; }
ftctl_xcolo_same_pair() { [[ "$scenario" != restart ]]; }
ftctl_xcolo_analyze_materialization_pipeline() {
  calls=$((calls+1))
  fields[xcolo_materialization_pipeline]=failed
  fields[xcolo_materialization_failure_layer]=pci_unassigned
  if [[ "$scenario" == missing ]]; then fields[xcolo_materialization_failure_layer]=pci_missing; fi
  if [[ "$scenario" == recover && "$calls" == 2 ]]; then
    fields[xcolo_materialization_pipeline]=ok
    fields[xcolo_materialization_failure_layer]=""
  fi
}
pci() {
  scenario=$1 checked=0 calls=0 code=0
  ftctl_xcolo_require_post_migrate_materialization_gate v peer || code=$?
  [[ "$code/$calls/$checked" == "$2" ]]
}
pci recover 0/2/1
pci permanent 1/4/0
for mode in missing restart mixed; do pci "$mode" 1/1/0; done
echo 'PCI retry and fail-closed conditions PASS'

(
  source lib/ftctl/libvirt_wrap.sh
  FTCTL_CAPTURE_QGA_ERRORS=1
  ftctl_cmd_run 2 stdout stderr status -- bash -c 'echo "domain is not running" >&2; exit 1' || :
  [[ "$status" == 1 && "$stderr" == "domain is not running" ]]
)
echo 'stderr capture PASS'
