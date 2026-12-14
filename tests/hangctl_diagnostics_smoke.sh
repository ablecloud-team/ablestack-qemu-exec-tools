#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/lib/hangctl/diagnostics.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
HANGCTL_STATE_DIR="$tmp/cache"
HANGCTL_EVIDENCE_DIR="$tmp/ev"
HANGCTL_EVIDENCE_ENABLE=1
HANGCTL_DRY_RUN=0
HANGCTL_QMP_START_MS=40
HANGCTL_QMP_END_MS=90
HANGCTL_QMP_RC=0
HANGCTL_OPERATION_STATE=NONE
HANGCTL_ACTIVITY_DETAIL='net_tx_dropped=10 disk_await_ms=7 disk_inflight=2 token=private-sentinel'
HANGCTL_GUEST_DETAIL='vcpu_wait_ns=300 qga_prior=1'
identity=11111111-1111-1111-1111-111111111111:101:44
ring="$tmp/cache/diagnostics/vm.json"
report="$tmp/ev/diagnostics/vm.json"
mkdir -p "$tmp/proc/sys/kernel/random" "$tmp/proc/pressure"
echo 22222222-2222-2222-2222-222222222222 > "$tmp/proc/sys/kernel/random/boot_id"
printf 'thp_collapse_alloc 15\ncompact_stall 67\nnuma_miss 19\nsecret 120\n' > "$tmp/proc/vmstat"
echo 'some avg10=0.0 total=143' > "$tmp/proc/pressure/memory"
for thread in '101/task/101:qemu-kvm' '101/task/102:CPU 0/KVM' '101/task/103:IO iothread1' '104:vhost-101' '105:khugepaged'; do
  path="$tmp/proc/${thread%%:*}"
  mkdir -p "$path"
  echo "${thread#*:}" > "$path/comm"
  echo '1 (comm) D' > "$path/stat"
  echo mmap_lock > "$path/wchan"
done
printf '101 (qemu-kvm) S %s44\n' "$(printf '0 %.0s' {1..18})" > "$tmp/proc/101/stat"
echo private-sentinel > "$tmp/proc/101/cmdline"
hangctl_log_event() { echo "$*" >> "$tmp/log"; }
hangctl__diagnostic_run() {
  sed "s|^ROOT = Path(\"/\")|ROOT = Path(\"$tmp\")|" | timeout -k 1 2 python3 -I -S - "$@"
}
sample() { hangctl_record_diagnostic vm "$identity" "$1" 50 "${2-}"; }
HANGCTL_DRY_RUN=1
sample SUSPECT dry
[[ -f "$ring" && ! -d "$tmp/ev" ]]
HANGCTL_DRY_RUN=0
HANGCTL_STATE_DIR="$tmp/live"
ring="$tmp/live/diagnostics/vm.json"
sample HEALTHY
HANGCTL_QMP_RC=143
sample QMP_DEGRADED incident-1
sample SUSPECT incident-1
sample RECOVERING incident-1
HANGCTL_QMP_RC=0
sample RECOVERED incident-1
[[ "$(stat -c %a "$report")" == 600 && "$(stat -c %a "$ring")" == 600 ]]
! grep -q private-sentinel "$report" "$ring" "$tmp/log"
python3 - "$report" <<'PY'
import json
import sys
with open(sys.argv[1]) as src:
    incident = json.load(src)
assert incident['incident_id'] == 'incident-1'
assert [s['phase'] for s in incident['opening']] == ['before_delay', 'first_delay']
first = incident['opening'][-1]
assert set(first['threads']['states']) == {'khugepaged_D','main_D','vcpu_D','io_D','vhost_D'}
assert first['qmp_rc'] == 143 and first['qmp_latency_ms'] == 50
assert first['host']['thp_collapse_alloc'] == 15 and first['host']['psi_memory_some_us'] == 143
assert first['signals']['disk_await_ms'] == 7 and first['signals']['vcpu_wait_ns'] == 300
assert [s['phase'] for s in incident['samples']] == ['delayed', 'after_action', 'recovered']
PY
rm "$tmp/proc/pressure/memory"
for n in {1..25}; do sample HEALTHY; done
sample HANG_CONFIRMED incident-2
grep -q 'memory_psi' "$report"
python3 -c 'import json,sys; assert len(json.load(open(sys.argv[1]))["samples"]) == 24' "$ring"
grep -q 'incident-2' "$report"
! grep -q 'incident-1' "$report"
for n in {1..25}; do sample SUSPECT incident-2; done
python3 - "$report" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    report = json.load(f)
assert len(report['samples']) == 24 and report['tail_evicted'] == 1
assert report['opening'][-1]['phase'] == 'first_delay'
for stage, items in [('normal', report['opening'][:-1]), ('suspect', report['samples'])]:
    print(stage, 'samples', len(items), 'max_collector_ms', max(item['collect_ms'] for item in items))
PY
HANGCTL_EVIDENCE_DIR="$tmp/proc/vmstat"
sample UNKNOWN incident-3
[[ "$HANGCTL_DIAGNOSTIC_DETAIL" == diag_status=unavailable* ]]
hangctl__diagnostic_run() { return 124; }
sample UNKNOWN
[[ "$HANGCTL_DIAGNOSTIC_DETAIL" == *diag_rc=124* ]]
echo 'hangctl diagnostic history smoke: ok'
