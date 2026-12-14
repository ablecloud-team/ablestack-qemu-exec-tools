#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/hangctl/libvirt_wrap.sh"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
HANGCTL_OPERATION_ROOT="$tmp/operations"
HANGCTL_VIRSH_TIMEOUT_SEC=1
uuid=11111111-1111-1111-1111-111111111111
hangctl__trim_one_line() { printf '%s' "$1"; }
hangctl_virsh() { printf -v "$2" '%s' "11111111-1111-1111-1111-111111111111"; printf -v "$4" 0; }
hangctl_log_event() { echo "$*" >> "$tmp/log"; }
hangctl_state_observe_operation() { :; }
act() {
  hangctl_operation_lock_valid "$HANGCTL_OPERATION_LOCK_UUID" || return 1
  echo action >> "$tmp/calls"
}
hangctl_with_operation_lock vm act
[[ $(wc -l < "$tmp/calls") == 1 ]]
exec {held}>"$HANGCTL_OPERATION_ROOT/locks/$uuid.lock"
flock -x "$held"
# A caller-supplied label cannot bypass an actual competing owner.
export HANGCTL_OPERATION_LOCK_UUID="$uuid"
export HANGCTL_OPERATION_LOCK_OWNER="$BASHPID"
export HANGCTL_OPERATION_LOCK_FD="$held"
hangctl_with_operation_lock vm act
[[ $(wc -l < "$tmp/calls") == 1 ]]
unset HANGCTL_OPERATION_LOCK_UUID HANGCTL_OPERATION_LOCK_OWNER HANGCTL_OPERATION_LOCK_FD
flock -u "$held"; exec {held}>&-
printf malformed > "$HANGCTL_OPERATION_ROOT/$uuid/orphan.json"
hangctl_with_operation_lock vm act
[[ $(wc -l < "$tmp/calls") == 1 ]]
rm "$HANGCTL_OPERATION_ROOT/$uuid/orphan.json"
# Both a failed directory scan and a newline-only lease are uncertain.
find() { return 1; }
hangctl_with_operation_lock vm act
unset -f find
lease="$HANGCTL_OPERATION_ROOT/$uuid/"$'\n'
touch "$lease"
hangctl_with_operation_lock vm act
rm "$lease"
[[ $(wc -l < "$tmp/calls") == 1 ]]

check_loss() {
  local id="$HANGCTL_OPERATION_LOCK_UUID"
  hangctl_operation_lock_valid "$id"
  ! hangctl_operation_lock_valid 22222222-2222-2222-2222-222222222222 || exit 1
  # A nested invocation must go through admission instead of trusting a label.
  hangctl_with_operation_lock vm act
  flock -u "$HANGCTL_OPERATION_LOCK_FD"
  ! hangctl_operation_lock_valid "$id" || exit 1
}
hangctl_with_operation_lock vm check_loss
check_replacement() {
  local path="$HANGCTL_OPERATION_ROOT/locks/$HANGCTL_OPERATION_LOCK_UUID.lock"
  mv "$path" "$path.old"
  touch "$path"
  ! hangctl_operation_lock_valid "$HANGCTL_OPERATION_LOCK_UUID" || exit 1
}
hangctl_with_operation_lock vm check_replacement
[[ $(wc -l < "$tmp/calls") == 1 ]]
for i in $(seq 1 50); do hangctl_with_operation_lock vm act; done
[[ $(wc -l < "$tmp/calls") == 51 ]]
echo 'PASS operation lock: busy/unknown protected, release resumes, repeated invocations complete'
