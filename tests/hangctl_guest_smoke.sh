#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
source "$repo/lib/hangctl/guest.sh"
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
vm='i-2-81-VM'
uuid=00000000-1234-1234-1234-012345678901
identity=$uuid:42:777
HANGCTL_STATE_DIR=$root/cache
cache=$HANGCTL_STATE_DIR/$vm.guest
run=$root/run/libvirt/qemu
xml=$run/$vm.xml
task=$root/proc/42/task
mkdir -p "$run" "$task" "$root/proc/sys/kernel/random" "$HANGCTL_STATE_DIR"
echo "$uuid" > "$root/proc/sys/kernel/random/boot_id"
echo 42 > "$run/$vm.pid"
cat > "$xml" <<XML
<domstatus pid="42"><domain><name>$vm</name><uuid>$uuid</uuid>
<vcpu current="2">128</vcpu><iothreads>1</iothreads></domain></domstatus>
XML

thread() {
  local tid=$1 state=$2 run_ns=${3:-100} ticks=${4:-777} wait_ns=${5:-200}
  local dir=$task/$tid
  mkdir -p "$dir"
  case "$tid" in
    42) echo qemu-kvm ;;
    43) echo 'CPU 0/KVM' ;;
    44|48) echo 'CPU 1/KVM' ;;
    45) echo 'IO iothread1' ;;
  esac > "$dir/comm"
  printf '%s (thread) %s %s %s 0\n' "$tid" "$state" "$(seq -s ' ' 1 18)" "$ticks" > "$dir/stat"
  printf '%s %s 100\n' "$run_ns" "$wait_ns" > "$dir/schedstat"
}
for tid in 42 43 44 45; do thread "$tid" S; done

hangctl__guest_run() {
  python3 -I -c '
import sys
from pathlib import Path
root = Path(sys.argv.pop())
source = sys.stdin.read().rsplit("main(*sys.argv[1:])", 1)[0]
exec(compile(source, "guest.sh", "exec"))
ROOT = root
time.monotonic_ns = lambda: int(os.environ["mock_tick"]) * 1000000000
main(*sys.argv[1:])
' "$@" "$root"
}

hangctl_virsh() {
  [[ "$*" == *qemu-agent-command* && "$*" == *guest-ping* ]]
  echo call >> "$root/calls"
  local rc=0 out='' err=''
  case "$fixture" in
    ok) out='{"return": {}}' ;;
    absent) rc=1; err='error: QEMU guest agent is not connected' ;;
    denied) rc=1; err='Command guest-ping has been disabled' ;;
    timeout) rc=143 ;;
    error) rc=1; err='monitor channel error secret-content' ;;
    malformed) out='{}' ;;
    *) exit 1 ;;
  esac
  printf -v "$2" '%s' "$out"
  printf -v "$3" '%s' "$err"
  printf -v "$4" '%s' "$rc"
}

export mock_tick=1000
HANGCTL_POLICY_VERSION=first
hangctl_focus_activity_locked() {
  local HANGCTL_FOCUS_IDENTITY=$identity
  hangctl_sample_guest "$vm" "$identity" 0
}
check() {
  local fixture=$1
  mock_tick=$((mock_tick + 1))
  if [[ "$fixture" == focus ]]; then
    hangctl_focus_activity_locked > "$root/output"
  else
    hangctl_sample_guest "$vm" "$identity" "${4:-1}" > "$root/output"
  fi
  if [[ "$HANGCTL_QGA_STATE $HANGCTL_CPU_STATE" != "$2" || "$HANGCTL_GUEST_DETAIL" != *"$3"* ]]; then
    echo "expected $* got $HANGCTL_QGA_STATE $HANGCTL_CPU_STATE $HANGCTL_GUEST_DETAIL" >&2
    exit 1
  fi
  [[ ! -s "$root/output" && "$HANGCTL_GUEST_DETAIL" =~ ^[a-z0-9_\ =]+$ ]]
}
check skip 'SKIPPED UNKNOWN' baseline 0
[[ ! -s "$root/calls" ]]
check absent 'ABSENT IDLE' qga_seen=0
check denied 'DENIED IDLE' qga_seen=0
check ok 'ALIVE IDLE' qga_prior=0
check timeout 'TIMEOUT IDLE' qga_prior=1
check timeout 'TIMEOUT IDLE' qga_prior=1
check error 'ERROR IDLE' qga_seen=0
check timeout 'TIMEOUT IDLE' qga_prior=0
check ok 'ALIVE IDLE' qga_prior=0
check malformed 'ERROR IDLE' qga_seen=0
check ok 'ALIVE IDLE' qga_prior=0
check absent 'ABSENT IDLE' qga_seen=0
check timeout 'TIMEOUT IDLE' qga_prior=0
check ok 'ALIVE IDLE' qga_prior=0
check denied 'DENIED IDLE' qga_seen=0
check timeout 'TIMEOUT IDLE' qga_prior=0
check ok 'ALIVE IDLE' qga_prior=0
check skip 'SKIPPED IDLE' qga_seen=0 0
check timeout 'TIMEOUT IDLE' qga_prior=0

# Ordinary focus ticks do not extend the last actual guest observation.
check ok 'ALIVE IDLE' qga_prior=0
HANGCTL_POLICY_VERSION='' check focus 'SKIPPED IDLE' qga_seen=1
check timeout 'TIMEOUT IDLE' qga_prior=1
mock_tick=$((mock_tick + 79))
check focus 'SKIPPED IDLE' qga_seen=1
mock_tick=$((mock_tick + 9))
check timeout 'TIMEOUT IDLE' qga_prior=1
mock_tick=$((mock_tick + 79))
check focus 'SKIPPED IDLE' qga_seen=1
mock_tick=$((mock_tick + 10))
check timeout 'TIMEOUT IDLE' qga_prior=0
check ok 'ALIVE IDLE' qga_prior=0
mock_tick=$((mock_tick + 90))
check timeout 'TIMEOUT UNKNOWN' sample_gap
[[ "$HANGCTL_GUEST_DETAIL" == *qga_seen=0* && "$HANGCTL_GUEST_DETAIL" == *qga_prior=0* ]]
check ok 'ALIVE IDLE' qga_prior=0
check focus 'SKIPPED IDLE' qga_seen=1
HANGCTL_POLICY_VERSION=second
check timeout 'TIMEOUT IDLE' qga_prior=0
check ok 'ALIVE IDLE' qga_prior=0
sed -i -E 's/"qga_ms":[0-9]+/"qga_ms":99999999999/' "$cache"
check timeout 'TIMEOUT IDLE' qga_prior=0
check ok 'ALIVE IDLE' qga_prior=0
check ok 'ALIVE IDLE' qga_prior=1
thread 43 R 900000 777 900
check ok 'ALIVE PROGRESS' vcpu_ran=1
thread 44 D
check timeout 'TIMEOUT UNKNOWN' blocked_or_traced
thread 44 t
check timeout 'TIMEOUT UNKNOWN' blocked_or_traced
for tid in 42 43 44 45; do thread "$tid" T 999999 777 900; done
check timeout 'TIMEOUT PROGRESS' vcpu_ran=2
check timeout 'TIMEOUT STOPPED' all_stopped
previous=$(cat "$cache")
hangctl_guest_still_stopped "$vm" "$identity"
for tid in 42 43 45; do
  thread "$tid" R 999999 777 900
  if hangctl_guest_still_stopped "$vm" "$identity"; then exit 1; fi
  thread "$tid" T 1000000 777 900
  if hangctl_guest_still_stopped "$vm" "$identity"; then exit 1; fi
  thread "$tid" T 999999 777 900
done
if hangctl_guest_still_stopped "$vm" "$uuid:42:778"; then exit 1; fi
if HANGCTL_POLICY_VERSION=changed hangctl_guest_still_stopped "$vm" "$identity"; then exit 1; fi
if mock_tick=$((mock_tick+91)) hangctl_guest_still_stopped "$vm" "$identity"; then exit 1; fi
[[ "$(cat "$cache")" == "$previous" ]]
thread 45 D 999999 777 900
check timeout 'TIMEOUT UNKNOWN' blocked_or_traced
thread 45 T 999999 777 900
check ok 'ALIVE UNKNOWN' inconclusive
thread 44 T 999999 999
check timeout 'TIMEOUT UNKNOWN' thread_change
rm -r "$task/44"
thread 48 T 999999 999
check timeout 'TIMEOUT UNKNOWN' thread_change
thread 48 T 0 999
check timeout 'TIMEOUT UNKNOWN' counter_reset
sed -i -E 's/"ms":[0-9]+/"ms":1/' "$cache"
check timeout 'TIMEOUT UNKNOWN' sample_gap
sed -i 's/current="2"/current="3"/' "$xml"
check timeout 'TIMEOUT UNKNOWN' sample_failed
[[ ! -e "$cache" ]]
sed -i 's/current="3"/current="2"/' "$xml"
check absent 'ABSENT UNKNOWN' baseline
echo 99 > "$run/$vm.pid"
check error 'ERROR UNKNOWN' sample_failed
[[ ! -e "$cache" ]]
echo 'PASS QGA status, vCPU and I/O progress, stopped, blocked, hotplug and identity'
