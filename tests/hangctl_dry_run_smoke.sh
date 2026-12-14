#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export LAB
LAB="$(mktemp -d)"
trap 'rm -rf "${LAB}"' EXIT

# Exercise the installed CLI layout, including the real config, locks, logging
# and action/restart guards. Only the inputs and mutation endpoints are mocked.
mkdir -p "$LAB/bin" "$LAB/lib/ablestack-qemu-exec-tools"
ln -s "$ROOT_DIR/lib/hangctl" "$LAB/lib/ablestack-qemu-exec-tools/hangctl"
ln -s "$ROOT_DIR/bin/ablestack_vm_hangctl.sh" "$LAB/bin/ablestack_vm_hangctl"
cli() {
  local command="$1"
  shift
  bash "$LAB/bin/ablestack_vm_hangctl" "$command" --config "$LAB/test.conf" "$@"
}
fail() { echo "FAIL: $*" >&2; exit 1; }

cat > "$LAB/base.conf" <<'CONF'
HANGCTL_RUN_DIR="$LAB/run"
HANGCTL_STATE_DIR="$LAB/run/state"
HANGCTL_LOCK_FILE="$LAB/run/lock"
HANGCTL_OPERATION_ROOT="$LAB/operations"
HANGCTL_LOG_DIR="$LAB/log"
HANGCTL_EVENTS_LOG="$LAB/log/events.log"
HANGCTL_EVIDENCE_DIR="$LAB/evidence"
HANGCTL_DUMP_DIR="$LAB/dumps"
HANGCTL_DUMP_MODE=crash
HANGCTL_LIBVIRTD_FAIL_THRESHOLD=2
HANGCTL_LIBVIRTD_RESTART_ENABLED=1
HANGCTL_CLUSTER_GUARD_ENABLE=0
HANGCTL_FTCTL_GUARD_ENABLE=0

mock_mutation() { printf '%s\n' "$*" >> "$LAB/mutations"; }
hangctl_storage_guard_vm_volumes() { mock_mutation storage; }
hangctl_collect_evidence_pre_action() { mock_mutation evidence; }
hangctl_collect_dump_pre_action() { mock_mutation dump; }
hangctl_libvirtd_restart_safe() { mock_mutation restart; }
kill() { mock_mutation kill "$@"; }
hangctl_virsh() {
  local -n output="$2" errors="$3" code="$4"
  output=''; errors=''; code=0
  case "$*" in
    *domuuid*) output=11111111-1111-1111-1111-111111111111 ;;
    *list*) output=test-vm ;;
    *) mock_mutation virsh "$@" ;;
  esac
}
hangctl_libvirtd_health_check_classified() {
  local -n status="$2" category="$3" extra="$4" code="$5"
  status=ok; category=ok; extra=''; code=0
  if [[ -f "$LAB/unhealthy" ]]; then
    status=fail; category=service_inactive; code=3
  fi
}
hangctl_detect_probe_maybe_act_one_vm() {
  local state_file="$HANGCTL_STATE_DIR/test-vm.state"
  printf '%s\n' "$HANGCTL_STATE_DIR" >> "$LAB/probes"
  if [[ -f "$state_file" && "$2" == 1 ]]; then
    hangctl_log_event detect vm.decision ok "$1" '' '' 'reason=test_confirmed final=confirmed'
    hangctl_action_handle_confirmed_vm "$1" test_confirmed running 4000 ''
  fi
  echo previous_observation > "$state_file"
}
CONF

set_config() {
  cp "$LAB/base.conf" "$LAB/test.conf"
  if (( $# )); then printf 'HANGCTL_DRY_RUN=%q\n' "$1" >> "$LAB/test.conf"; fi
}
log="$LAB/log/events.log"
expect_start() {
  grep -F "\"event\":\"$1.start\"" "$log" | tail -n 1 | grep -q "\"dry_run\":\"$2\".*\"dry_run_source\":\"$3\"" ||
    fail "wrong mode for $1 (expected $2 from $3)"
}

for invalid in '' yes 01 2; do
  set_config "$invalid"
  for command in scan check act health; do
    args=()
    if [[ "$command" == act || "$command" == check ]]; then args=(--vm test-vm); fi
    rc=0
    cli "$command" "${args[@]}" 2>"$LAB/error" || rc=$?
    [[ "$rc" == 2 ]] || fail "invalid config accepted for $command"
    grep -q 'HANGCTL_DRY_RUN.*source=config' "$LAB/error" || fail 'missing invalid source'
    tail -n 1 "$log" | grep -q 'config.invalid.*invalid_dry_run' || fail 'missing config error'
  done
done
[[ ! -e "$LAB/run" && ! -e "$LAB/probes" ]] || fail 'ran with invalid settings'

set_config 1
cli scan
expect_start scan 1 config
cli act --vm test-vm
expect_start act 1 config
grep -q 'vm.decision.*test_confirmed' "$log" || fail 'missing dry-run decision'
grep -q 'incident.end.*dry_run.*test_confirmed.*planned_action' "$log" || fail 'dry-run action bypassed'
cli check --vm test-vm
expect_start check 1 config
cli health >/dev/null
expect_start health 1 config
[[ ! -e "$LAB/dumps" && ! -e "$LAB/evidence" ]] || fail 'created action directories'

set_config 0
cli scan --dry-run
expect_start scan 1 cli
touch "$LAB/unhealthy"
cli scan --dry-run
cli scan --dry-run
grep -q 'libvirtd.restart.skip.*dry_run.*planned_action' "$log" || fail 'no simulated restart'
[[ ! -e "$LAB/run/state/libvirtd.failcount" ]] || fail 'live restart state consumed'
cli scan
expect_start scan 0 config
[[ "$(cat "$LAB/run/state/libvirtd.failcount")" == 1 ]] || fail 'live threshold consumed'
rm "$LAB/unhealthy"

set_config
cli check --vm test-vm
expect_start check 0 default
[[ ! -e "$LAB/run/state/test-vm.state" ]] || fail 'observation armed a real action'
: > "$log"
cli act --vm test-vm
expect_start act 0 default
! grep -q 'test_confirmed' "$log" || fail 'live action inherited simulated history'
[[ -f "$LAB/run/state/test-vm.state" ]] || fail 'real state not recorded'
[[ ! -s "$LAB/mutations" ]] || fail "unexpected mutation: $(cat "$LAB/mutations")"
echo 'hangctl CLI dry run smoke: ok'
