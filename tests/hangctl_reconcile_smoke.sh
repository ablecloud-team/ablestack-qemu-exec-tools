#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source lib/hangctl/timeline.sh
source lib/hangctl/liveness.sh
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
HANGCTL_STATE_DIR=$tmp HANGCTL_OPERATION_ROOT=$tmp/operation
umask 077
mkdir -p "$HANGCTL_OPERATION_ROOT/locks"
uuid=11111111-1234-4321-9988-123456789abc
claim="$tmp/vm.recovery"
printf '%s %s:42:76 100 case1 stop_unconfirmed\n' "$(hangctl_boot_id)" "$uuid" >"$claim"
touch "$tmp/vm.state" "$tmp/neighbour.state"
hangctl_log_event() { :; }
hangctl_verify_vm_stopped() { [[ -f "$tmp/confirmed" ]]; }
hangctl_state_reset_vm() { rm -f "$tmp/$1.state"; }
HANGCTL_TARGET_VM=neighbour
hangctl_sweep_missing neighbour
[[ -f "$tmp/vm.state" ]]
HANGCTL_TARGET_VM=vm
hangctl_sweep_missing neighbour
[[ ! -e "$tmp/vm.state" && -f "$tmp/neighbour.state" ]]
touch "$tmp/confirmed"
exec 97>>"$HANGCTL_OPERATION_ROOT/locks/$uuid.lock"
flock -n 97
hangctl_sweep_missing neighbour
grep -q ' stop_unconfirmed$' "$claim"
exec 97>&-
hangctl_sweep_missing vm neighbour
grep -q ' stop_unconfirmed$' "$claim"
hangctl_sweep_missing neighbour
grep -q ' stopped$' "$claim"
echo 'PASS delayed stop reconciled after state cleanup without lock or filter bypass'
