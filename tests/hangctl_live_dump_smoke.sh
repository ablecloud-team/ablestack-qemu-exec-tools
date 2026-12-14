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
HANGCTL_STATE_DIR="$tmp"
HANGCTL_DUMP_MAX_PER_SCAN=1
HANGCTL_SCAN_ID=test
hangctl_get_scan_id() { echo "$HANGCTL_SCAN_ID"; }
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
  local file='' digest='' bytes=0
  hangctl_collect_dump_pre_action test-vm "$1" file digest bytes "$identity"
}
HANGCTL_DUMP_MODE=crash
if dump forbidden; then exit 1; fi
HANGCTL_DUMP_MODE=live
HANGCTL_DRY_RUN=1
dump dry-run
[[ ! -e "$tmp/commands" ]]
HANGCTL_DRY_RUN=0
for exit_code in 1 124 137 143 empty; do
  HANGCTL_SCAN_ID="fail-$exit_code"
  if dump "failure-$exit_code"; then exit 1; fi
  [[ ! -e "$tmp/evidence/$HANGCTL_SCAN_ID/failure-$exit_code/test-vm/dump.pointer" ]]
done
exit_code=0
HANGCTL_SCAN_ID=test
file='' digest='' bytes=0
hangctl_collect_dump_pre_action test-vm valid file digest bytes "$identity"
[[ -s "$file" && "$bytes" == 7 && "$digest" =~ ^[a-f0-9]{64}$ ]]
[[ -f "$tmp/evidence/test/valid/test-vm/dump.pointer" ]]
grep -q 'dump.end timeout' "$tmp/log"
grep -q 'dump.end ok test-vm valid' "$tmp/log"

# Siblings share scan admission even when their process-local variables differ.
HANGCTL_SCAN_ID=parallel
HANGCTL_DUMP_MAX_PER_SCAN=2
: > "$tmp/commands"
pids=()
for n in {1..8}; do
  (dump "concurrent-$n") &
  pids+=("$!")
done
for child in "${pids[@]}"; do wait "$child"; done
[[ "$(wc -l < "$tmp/commands")" == 2 ]]
[[ "$(grep -c reason=rate_limited "$tmp/log")" == 6 ]]
HANGCTL_SCAN_ID=next
(dump next-scan)
[[ "$(wc -l < "$tmp/commands")" == 3 ]]
HANGCTL_SCAN_ID=parallel
(dump old-scan)
[[ "$(wc -l < "$tmp/commands")" == 3 && ! -e "$tmp/.dump-slots.new" ]]
HANGCTL_DUMP_MAX_PER_SCAN=1
HANGCTL_SCAN_ID=timeout-quota
exit_code=124
if dump timed-out; then exit 1; fi
exit_code=0
(dump late)
[[ "$(wc -l < "$tmp/commands")" == 4 ]]

# The journal and XML may contain credentials. Retain only structured fields.
HANGCTL_POLICY=default
HANGCTL_EVIDENCE_ENABLE=1
HANGCTL_EVIDENCE_DUMPXML=1
HANGCTL_SCAN_ID=filtered
timeout() {
  case "$*" in
    *'journalctl -u libvirtd --since 180 seconds ago '*)
      echo '{"__REALTIME_TIMESTAMP":"201","_PID":"99","PRIORITY":"3","MESSAGE":"monitor timeout password=redaction-sentinel"}' ;;
    *dumpxml*) echo '<domain><memory>123</memory><metadata>redaction-sentinel</metadata><devices><interface><target dev="vnet8"/></interface></devices></domain>' ;;
    *dominfo*) printf 'CPU(s):  2\nDescription: redaction-sentinel\n' ;;
    *domuuid*) echo "${identity%%:*}" ;;
    *domstate*) echo 'running' ;;
    *) return 99 ;;
  esac
  echo 'redaction-sentinel' >&2
}
hangctl_collect_evidence_pre_action test-vm first qmp_no_response running 130 ''
dir="$HANGCTL_EVIDENCE_DIR/filtered/first/test-vm"
grep -q '"category":"timeout"' "$dir/journal.libvirtd.txt"
grep -q 'vnet8' "$dir/virsh.dumpxml.xml"
grep -q 'CPU(s)' "$dir/virsh.dominfo.txt"
[[ "$(stat -c %a "$dir/journal.libvirtd.txt")" == 600 ]]
! grep -r -q redaction-sentinel "$tmp/evidence"
printf 'hangctl live dump smoke: ok\n'
