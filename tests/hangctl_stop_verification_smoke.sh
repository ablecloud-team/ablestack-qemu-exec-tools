#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/lib/hangctl/actions.sh"
HANGCTL_VERIFY_TIMEOUT_SEC=1
vm_uuid=11111111-1111-1111-1111-111111111111
read -r -a proc_fields <<< "$(cat /proc/$$/stat)"
identity="$vm_uuid:$$:${proc_fields[21]}"
fail() { echo "FAIL: $*" >&2; exit 1; }
if hangctl_original_process_gone "$identity"; then fail 'present process'; fi
hangctl_original_process_gone "$vm_uuid:$$:1" || fail 'reused PID not distinguished'
if hangctl_original_process_gone "$vm_uuid:$$:invalid"; then fail 'bad identity'; fi

hangctl_log_event() { logged="$3 ${7-}"; }
hangctl_virsh() {
  local -n answer="$2" diagnostic="$3" status="$4"
  case "$*" in
    *"domstate $vm_uuid") answer="$state"; diagnostic="$error"; status="$query_rc" ;;
    *'list --all --uuid') answer="$uuid_body"; diagnostic=''; status="$inventory_rc" ;;
    *'list --all') answer="$inventory_body"; diagnostic=''; status="$inventory_rc" ;;
    *) fail "unexpected call: $*" ;;
  esac
  return "$status"
}
verify() {
  local want="$1" generation="$2" rc=0
  logged=''
  hangctl_verify_vm_stopped test-vm test-id "$generation" || rc=$?
  [[ "$rc" == "$want" ]] || fail "expected rc=$want, got $rc for $state: $logged"
  if [[ "$want" == 0 ]]; then
    [[ "$logged" == "ok "*"result=stopped "*"service_recovery=unverified" ]] || fail "$logged"
  else
    [[ "$logged" == "fail "*"result=stop_unconfirmed "* ]] || fail "$logged"
  fi
}

# A stale/unknown process observation cannot become a successful stop.
error=''; query_rc=0; state='shut off'; inventory_rc=0
inventory_body=$' Id   Name   State\n--------------------'
verify 1 "$identity"
verify 1 ''
# Exercise the same verifier on a later scan after the original PID exits.
true &
old_pid=$!
wait "$old_pid"
prior="$vm_uuid:$old_pid:1"
for state in '' unknown blocked running 'paused (user)' shutdown crashed 'shut off (unknown)' $'shut off\nrunning'; do
  verify 1 "$prior"
done
state='shut off'
verify 0 "$prior"
state=''
for query_rc in 1 124 137 143; do
  error='error: failed to connect to the hypervisor'
  verify 1 "$prior"
done
query_rc=1
error="error: Domain not found: no domain with matching uuid '$vm_uuid'"
inventory_rc=1; verify 1 "$prior"
inventory_rc=0; inventory_body=''; verify 1 "$prior"
inventory_body=$' Id   Name   State\n--------------------\n 9    test-vm   running'
verify 1 "$prior"
inventory_body=$' Id   Name   State\n--------------------\n 9    other-vm  running'
uuid_body=22222222-2222-2222-2222-222222222222
verify 0 "$prior"
error="error: failed to get domain '$vm_uuid'"
verify 0 "$prior"
uuid_body="$vm_uuid"
verify 1 "$prior"
uuid_body=''
verify 1 "$prior"
inventory_body=$' Id   Name   State\n--------------------'
verify 0 "$prior"
printf 'hangctl stop verification smoke: ok\n'
