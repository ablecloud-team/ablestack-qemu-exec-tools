#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
source "$repo/lib/hangctl/focus.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
HANGCTL_STATE_DIR=$tmp
HANGCTL_SCAN_ID="scan-1"
identity=12345678-1234-1234-1234-123456789012:42:800
fresh=12345678-1234-1234-1234-123456789012:43:900
echo 100 > "$tmp/clock"
touch "$tmp/log"
hangctl_mono_sec() { cat "$tmp/clock"; }
hangctl_qemu_identity() {
  if [[ "$1" == replaced ]]; then echo "$fresh"; else echo "$identity"; fi
}
hangctl_log_event() { echo "$*" >> "$tmp/log"; }
hangctl_with_operation_lock() (
  local vm=$1 cb=$2
  exec {fd}>"$tmp/op-$vm"
  flock -n "$fd" || { echo collision >> "$tmp/log"; return 0; }
  "$cb" "$vm"
)
hangctl_focus_activity_locked() {
  [[ "$HANGCTL_FOCUS_IDENTITY" == "$identity" ]]
  if [[ "$1" == slow ]]; then command sleep 0.55; fi
  echo "$1 activity" >> "$tmp/log"
}
full_locked() {
  echo "$1 full" >> "$tmp/log"
  if [[ "$1" == recovered ]]; then hangctl_focus_clear "$1"; fi
}
hangctl_detect_probe_maybe_act_one_vm() {
  [[ "$2" == 1 && "$HANGCTL_FOCUS_IDENTITY" == "$identity" ]]
  hangctl_with_operation_lock "$1" full_locked
}
sleep() {
  # Let the previous batch finish before advancing the virtual clock. The
  # intentionally slow VM is still running while the fast VM polls again.
  command sleep 0.12
  flock -n "$tmp/global" true
  flock -n "$tmp/op-fast" true
  local stamp
  stamp=$(hangctl_mono_sec)
  echo "$((stamp+$1))" > "$tmp/clock"
  echo "$1" >> "$tmp/sleeps"
}
hangctl_focus_set fast "$identity"
hangctl_focus_run fast
[[ ! -d "$tmp/focus" ]]
HANGCTL_SCAN_START=100
hangctl_focus_set stale "$identity"
HANGCTL_SCAN_ID="scan-2"
hangctl_focus_run healthy stale
[[ ! -e "$tmp/sleeps" ]]
for vm in slow fast recovered replaced; do hangctl_focus_set "$vm" "$identity"; done
hangctl_focus_run slow fast recovered replaced healthy stale
[[ $(grep -c '^fast activity$' "$tmp/log") == 5 ]]
[[ $(grep -c '^fast full$' "$tmp/log") == 5 ]]
[[ $(grep -c '^recovered activity$' "$tmp/log") == 1 ]]
[[ $(grep -c '^recovered full$' "$tmp/log") == 1 ]]
[[ ! -f "$tmp/focus/recovered.pending" && ! -f "$tmp/focus/replaced.pending" ]]
grep -q stale_identity "$tmp/log"
! grep -Eq '^(collision|healthy |stale |replaced )' "$tmp/log"
[[ $(<"$tmp/clock") == 150 ]]
[[ $(wc -l < "$tmp/sleeps") == 10 ]]
# Simulate a second invocation while a polling worker is still in flight.
exec {held}>"$tmp/focus/fast.worker"
flock -x "$held"
hangctl__focus_poll fast 2
[[ $(grep -c '^fast full$' "$tmp/log") == 5 ]]
flock -u "$held"
exec {held}>&-
# Stale boot, invalid marker and superseded scan start do no work.
sed -i 's/^[^ ]*/wrong-boot/' "$tmp/focus/fast.pending"
printf 'bad\n' > "$tmp/focus/bad.pending"
HANGCTL_SCAN_START=150
hangctl_focus_run fast bad slow
[[ $(<"$tmp/clock") == 150 ]]
hangctl_focus_set fast "$identity"
echo 191 > "$tmp/clock"
hangctl_focus_run fast
[[ $(<"$tmp/clock") == 200 ]]
[[ $(grep -c '^fast full$' "$tmp/log") == 6 ]]
[[ $(grep -c '^fast activity$' "$tmp/log") == 6 ]]
echo 'PASS focus cadence, bounded overlap, recovery, identity and stale marker handling'
