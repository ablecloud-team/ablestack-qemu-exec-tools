#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
source lib/ftctl/config.sh
source lib/ftctl/blockcopy.sh
source lib/ftctl/xcolo.sh
ftctl_config_init_defaults
[[ $(ftctl_xcolo_rbd_commandline_backend) == krbd ]]
if FTCTL_XCOLO_RBD_COMMANDLINE_BACKEND=typo ftctl_xcolo_rbd_commandline_backend 2>/dev/null; then exit 1; fi
FTCTL_LIB_BASE="$PWD/lib"
FTCTL_PROFILE_PRIMARY_URI=p
FTCTL_PROFILE_SECONDARY_URI=s
FTCTL_PROFILE_XCOLO_MIGRATE_URI=tcp:peer:9400
FTCTL_XCOLO_POST_MIGRATE_ROLE_TRANSITION_WAIT_SEC=4
declare -A data=()
ftctl_state_get() { echo "${data[$2]-}"; }
ftctl_state_set() { shift; for kv in "$@"; do data[${kv%%=*}]=${kv#*=};done; }
ftctl_log_event() { :; }
sleep() { :; }
data[xcolo_overlay_generation]=protect-test-1
rt='sda|/dev/rbd/pool/source|raw|/primary|/dev/rbd/pool/peer|/hidden|/active|raw'
paths=$(ftctl_xcolo_krbd_adapters test "$rt" path)
[[ "$paths" == '/dev/rbd/pool/source|/run/ftctl-krbd-'*'|krbd;/dev/rbd/pool/peer|/run/ftctl-krbd-'*'|krbd' ]]
[[ -z "$(ftctl_xcolo_krbd_adapters test 'sda|/a|qcow2|/b|/c|/d|/e|qcow2' path)" ]]
ftctl_xcolo_sample_identity() {
  if [[ $case_id == restarted && $2 == s && $poll -gt 0 ]];then echo other;else echo "$2-live";fi
}
ftctl_xcolo_post_migrate_secondary_failure_detected() { return 1; }
ftctl_xcolo_capture_post_migrate_secondary_failure_evidence() { :; }
ftctl_xcolo_secondary_qemu_assert_memory_region_container_observed() { return 1; }
ftctl_xcolo_capture_post_migrate_transition_state() {
  poll=$((poll+1))
  local m=colo state=running role=secondary
  if [[ $case_id == early || $poll == 1 ]];then m=active;state=inmigrate;role=none;fi
  if [[ $case_id == transient && $poll == 2 ]];then m=;state=;fi
  if [[ $case_id == mismatch ]];then role=primary;fi
  ftctl_state_set "$1" xcolo_post_migrate_role_transition_primary_migrate_status=colo \
    xcolo_post_migrate_role_transition_secondary_migrate_status="$m" \
    xcolo_post_migrate_role_transition_secondary_status="$state" \
    xcolo_post_migrate_role_transition_primary_status=running \
    xcolo_post_migrate_role_transition_primary_colo_mode=primary \
    xcolo_post_migrate_role_transition_secondary_colo_mode="$role" \
    xcolo_post_migrate_role_transition_chardev_contract_ready=yes \
    xcolo_post_migrate_role_transition_chardev_contract_query_transient=no
}
for case_id in healthy transient early mismatch restarted;do
  poll=0;rc=0
  ftctl_xcolo_wait_post_migrate_role_transition vm peer || rc=$?
  case "$case_id" in
    healthy) [[ $rc == 0 && $poll == 2 ]] ;;
    transient) [[ $rc == 0 && $poll == 3 ]] ;;
    *) [[ $rc != 0 ]] ;;
  esac
done
case_id=healthy
FTCTL_XCOLO_INITIAL_MIB=512
ftctl_xcolo_qmp() { printf -v "$4" '%s' "{\"return\":{\"max-bandwidth\":$bw}}";printf -v "$5" 0; }
ftctl_xcolo_qmp_require_ok() {
  if [[ $3 == *migrate-set-parameters* ]];then bw=$(jq -r '.arguments["max-bandwidth"]' <<<"$3");else [[ "$bw" == 536870912 ]];fi
}
ftctl_xcolo_activate_primary_filters_after_migrate() { return "$fail"; }
for fail in 0 1;do
  bw=134217728;rc=0
  ftctl_xcolo_initial_transfer vm peer || rc=$?
  [[ "$rc" == "$fail" && "$bw" == 134217728 ]]
done
echo 'FT krbd adapter plan, transition and bandwidth recovery PASS'

source lib/ftctl/orchestrator.sh
ftctl_local_health() { [[ "$2" == vm ]]; }
ftctl_xcolo_qmp() { printf -v "$4" %s "$sample";printf -v "$5" %s "$status"; }
ftctl_log_event() { event="$2/$3"; }
data[xcolo_disk_plan]='sda|/dev/rbd/p/v|raw|block|/dev/rbd/p/w'
sample='{"return":[{"removable":true},{"removable":false,"io-status":"ok","inserted":{"node-name":"ftctl-colo-sda","ro":false}}]}'
status=0
ftctl_orchestrator_sample_ft_inventory vm
[[ "$event" == inventory.disks/ok ]]
event=''
ftctl_orchestrator_sample_ft_inventory vm
[[ -z "$event" ]]
data[ft_inventory_sample_epoch]=0
sample="${sample/sda/sdb}"
ftctl_orchestrator_sample_ft_inventory vm
[[ "$event" == inventory.disks/fail ]]
data[ft_inventory_sample_epoch]=0
status=1
ftctl_orchestrator_sample_ft_inventory vm
[[ "$event" == inventory.disks/warn ]]
echo 'FT VM-scoped inventory PASS'
