#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
for file in config state_cache focus timeline liveness actions libvirt_wrap; do
  # shellcheck disable=SC1090
  source "$root/lib/hangctl/$file.sh"
done
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
hangctl_config_init_defaults
HANGCTL_STATE_DIR=$tmp HANGCTL_DUMP_ENABLE=0 HANGCTL_QMP_MS=5000
HANGCTL_OPERATION_LOCK_UUID=11111111-1111-4111-8111-111111111111
# Model the detector callback under the real exclusive per-VM lock.
HANGCTL_OPERATION_ROOT=$tmp/operations
mkdir -m 0700 "$HANGCTL_OPERATION_ROOT" "$HANGCTL_OPERATION_ROOT/locks" "$HANGCTL_OPERATION_ROOT/$HANGCTL_OPERATION_LOCK_UUID"
HANGCTL_OPERATION_LOCK_OWNER=$BASHPID
exec {HANGCTL_OPERATION_LOCK_FD}>>"$HANGCTL_OPERATION_ROOT/locks/$HANGCTL_OPERATION_LOCK_UUID.lock"
flock -nx "$HANGCTL_OPERATION_LOCK_FD"
generation=$HANGCTL_OPERATION_LOCK_UUID:23:99
hangctl_mono_sec() { echo "$fixture_time"; }
hangctl_new_incident_id() { echo "test-$fixture_time"; }
hangctl_log_event() { printf '%s %s\n' "$2" "$7" >> "$tmp/events"; }
hangctl_guest_still_stopped() { [[ "$HANGCTL_CPU_STATE" == STOPPED ]]; }
hangctl_probe_operation() { printf -v "$2" NONE; printf -v "$3" OK; printf -v "$4" running; }
hangctl_classify_protection() { echo NONE; }
hangctl_ftctl_guard_should_skip_action() { return 1; }
hangctl_qemu_identity() { echo "$generation"; }
hangctl_probe_qmp_query_status() { printf -v "$2" ''; printf -v "$3" 143; }
hangctl_collect_evidence_pre_action() { :; }
hangctl_virsh() {
  case "$*" in
    *destroy*) echo "$fixture_time" >> "$tmp/destroy"; printf -v "$4" 0; gone=1 ;;
    *domstate*) printf -v "$2" 'shut off'; printf -v "$4" 0 ;;
    *) return 1 ;;
  esac
}
hangctl_original_process_gone() { [[ "$gone" == 1 ]]; }
hangctl_resolve_policy() {
  HANGCTL_EFFECTIVE_MODE=$mode HANGCTL_REQUESTED_MODE=$mode
  HANGCTL_POLICY_VERSION="$rev" HANGCTL_EFFECTIVE_WINDOW=120
  HANGCTL_WORKER_REQUIRED=0 HANGCTL_POLICY_DETAIL=''
  if [[ "$HANGCTL_DRY_RUN" == 1 ]]; then HANGCTL_EFFECTIVE_MODE=observe; fi
}
hangctl_sample_guest() {
  HANGCTL_CPU_STATE=$cpu HANGCTL_QGA_STATE=$qga HANGCTL_GUEST_DETAIL="qga_prior=$seen"
}
hangctl_sample_activity() {
  HANGCTL_NET_STATE=$net HANGCTL_DISK_STATE=$disk HANGCTL_DISK_AUX=$aux HANGCTL_ACTIVITY_DETAIL=''
}
hangctl_shared_health() { HANGCTL_SHARED_STATE=$shared HANGCTL_SHARED_DETAIL=''; }
observe() {
  fixture_time=$1
  hangctl_liveness_evaluate test "$generation" running "${2-}" "${3-143}" 1
}
expect() { [[ $HANGCTL_OBSERVATION_STATE == "$1" ]] || { tail -n 5 "$tmp/events"; exit 1; }; }
mode=auto rev=one net=NO_PROGRESS disk=NO_PROGRESS aux=0 shared=OK cpu=IDLE qga=ABSENT seen=0 gone=0
observe 100 running 0; expect HEALTHY
net=PROGRESS
for t in 170 229 289 329 399; do observe "$t"; expect QMP_DEGRADED; done
[[ "$HANGCTL_QMP_AGE" == 229 && "$HANGCTL_STOPPED_AGE" == 0 ]]
net=NO_PROGRESS disk=PROGRESS aux=1
observe 409; expect UNKNOWN
aux=0; observe 419; expect QMP_DEGRADED
disk=NO_PROGRESS; cpu=PROGRESS
observe 429; expect UNKNOWN
cpu=IDLE qga=ALIVE
observe 439; expect QMP_DEGRADED
qga=TIMEOUT seen=1
observe 449 running 0; expect GUEST_UNRESPONSIVE
cpu=STOPPED
for shared in STORAGE_DEGRADED HOST_DEGRADED IO_STALLED UNKNOWN; do
  observe "$((fixture_time+10))"; expect "$shared"
done
shared=OK
for t in 500 560 620 630; do observe "$t"; expect SUSPECT; done
# Replace a policy and verify that its predecessor cannot grant authority.
rev=two; observe 640; expect SUSPECT
[[ $HANGCTL_CONFIRMATIONS == 0 ]]
for t in 700 760 770; do observe "$t"; expect SUSPECT; done
[[ ! -f "$tmp/destroy" ]]
observe 780; expect HANG_CONFIRMED
[[ "$(cat "$tmp/destroy")" == 780 && "$HANGCTL_ACTION_RESULT" == stopped ]]
observe 790; expect RECOVERING
generation=$HANGCTL_OPERATION_LOCK_UUID:24:150
qga=ALIVE cpu=PROGRESS
observe 800 running 0; expect RECOVERED
qga=TIMEOUT cpu=STOPPED
for t in 810 870 930 940 950; do observe "$t"; expect RECOVERING; done
[[ "$(wc -l < "$tmp/destroy")" == 1 ]]
# A stopped process with no corroborating prior guest signal is unknown.
seen=0; observe 2600; expect UNKNOWN
mode=manual seen=1
for t in 2610 2670 2730 2740 2750; do observe "$t"; done
expect HANG_CONFIRMED
[[ "$(wc -l < "$tmp/destroy")" == 1 ]]
echo 'PASS activity veto, protected common delays, positive stop, policy rollover, recovery and cooldown'
