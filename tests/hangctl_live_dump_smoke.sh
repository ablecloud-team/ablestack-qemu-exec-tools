#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/lib/hangctl/libvirt_wrap.sh"
source "$ROOT/lib/hangctl/evidence.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
HANGCTL_DUMP_DIR="$tmp/dumps"
HANGCTL_EVIDENCE_DIR="$tmp/evidence"
HANGCTL_DUMP_ENABLE=1
HANGCTL_DUMP_TIMEOUT_SEC=1
HANGCTL_DRY_RUN=0
identity=11111111-1111-1111-1111-111111111111:1234:1
hangctl_get_scan_id() { echo test; }
hangctl_fs_free_gb() { echo 100; }
hangctl_log_event() { echo "$*" >> "$tmp/log"; }
timeout() {
  printf '%s\n' "$*" >> "$tmp/commands"
  [[ "$*" == *"dump --memory-only --live ${identity%%:*} "* ]] || return 99
  if [[ "$exit_code" != empty ]]; then
    printf partial > "${!#}"
    return "$exit_code"
  fi
}
dump() {
  local file='' digest='' size=0
  hangctl_collect_dump_pre_action test-vm "$1" file digest size "$identity"
}
HANGCTL_DUMP_MODE=crash
if dump forbidden; then exit 1; fi
HANGCTL_DUMP_MODE=live
HANGCTL_DRY_RUN=1
dump dry-run
[[ ! -e "$tmp/commands" ]]
HANGCTL_DRY_RUN=0
for exit_code in 1 124 137 143 empty; do
  if dump "failure-$exit_code"; then exit 1; fi
  [[ ! -e "$tmp/evidence/test/failure-$exit_code/test-vm/dump.pointer" ]]
done
exit_code=0
dump valid
[[ -f "$tmp/evidence/test/valid/test-vm/dump.pointer" ]]
grep -q 'dump.end timeout' "$tmp/log"
grep -q 'dump.end ok test-vm valid' "$tmp/log"
printf 'hangctl live dump smoke: ok\n'
