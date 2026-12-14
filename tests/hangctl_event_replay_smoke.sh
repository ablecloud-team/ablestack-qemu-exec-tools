#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/lib/hangctl/common.sh"
source "$ROOT/lib/hangctl/logging.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
HANGCTL_EVENTS_LOG="$tmp/events.log"
HANGCTL_SCAN_ID=test-scan
HANGCTL_DRY_RUN=0
HANGCTL_OBSERVATION_VM=vm
HANGCTL_IDENTITY=11111111-1111-1111-1111-111111111111:71:201
HANGCTL_POLICY_VERSION=v3
HANGCTL_EFFECTIVE_MODE=auto
HANGCTL_LOG_MAX_SIZE_MB=0
HANGCTL_LOG_ROTATE_COUNT=2
for state in HEALTHY SUSPECT UNKNOWN PROTECTED HOST_DEGRADED STORAGE_DEGRADED QMP_DEGRADED GUEST_UNRESPONSIVE; do
  HANGCTL_INCIDENT_ID="case-$state"
  HANGCTL_OBSERVATION_STATE="$state"
  hangctl_log_event detect vm.decision warn vm '' 143 \
    "previous=HEALTHY final=$state verdict=DEFER reason=case_$state qmp_ms=5003 qmp_rc=143 qmp_age=78 stopped_age=0 confirmations=0 net_state=PROGRESS disk_state=UNKNOWN failures=2"
done
HANGCTL_INCIDENT_ID=stopped
hangctl_log_event detect vm.decision ok vm '' 143 'final=HANG_CONFIRMED verdict=ALLOW reason=stopped_threads window=120 confirmations=3'
hangctl_log_event action action.gate ok vm stopped '' 'phase=destroy verdict=ALLOW reason=confirmed_by_policy'
hangctl_log_event action action.destroy ok vm stopped 0 'password=do-not-emit err_url=do-not-emit job_error=do-not-emit raw=do-not-emit xml=do-not-emit'
hangctl_log_rotate_if_needed
hangctl_log_event verify verify.domstate ok vm stopped 0 'result=stopped service_recovery=unverified'
hangctl_log_event action incident.end ok vm stopped '' 'result=stopped service_recovery=unverified'
HANGCTL_INCIDENT_ID=held
hangctl_log_event detect vm.decision ok vm held 143 'final=HANG_CONFIRMED reason=stopped_threads'
hangctl_log_event action action.gate skip vm held '' 'phase=term verdict=DEFER reason=qmp_recovered'
hangctl_log_event action incident.end skip vm held '' 'result=deferred reason=qmp_recovered'
HANGCTL_INCIDENT_ID=recovered
hangctl_log_event action incident.end fail vm '' '' 'result=stop_unconfirmed reason=destroy_timeout'
hangctl_log_event verify verify.domstate ok vm '' 1 'result=stopped note=transient_domain_gone'
hangctl_log_event detect vm.decision ok vm '' '' 'previous=SUSPECT final=RECOVERING reason=await_service'
hangctl_log_event detect vm.decision ok vm '' '' 'previous=RECOVERING final=RECOVERED reason=service_verified'
HANGCTL_DRY_RUN=1
hangctl_log_event action incident.end ok vm recovered '' 'result=dry_run planned_action=destroy'
hangctl_log_event detect vm.decision ok other '' '' 'final=HEALTHY reason=unrelated'
hangctl_log_event_console check check.end ok vm '' '' 'done=1' > "$tmp/console"
cat > "$tmp/legacy" <<'JSON'
{"ts":"2026-01-02T03:04:05+09:00","scan_id":"old","vm":"legacy","event":"vm.decision","stage":"detect","result":"ok","details":{"final":"confirmed","reason":"qmp_no_response","err_url":"do-not-emit"}}
{"event":
JSON
! grep -q do-not-emit "$tmp/events.log" "$tmp/events.log.1"
hangctl_replay_events "$tmp/legacy" "$tmp/events.log.1" "$tmp/events.log" > "$tmp/forward" 2>"$tmp/warn"
tac "$tmp/events.log" "$tmp/events.log.1" "$tmp/legacy" > "$tmp/reverse"
hangctl_replay_events "$tmp/reverse" "$tmp/reverse" > "$tmp/back" 2>/dev/null
cmp "$tmp/forward" "$tmp/back"
! grep -q do-not-emit "$tmp/forward"
grep -q 'skipped 1 invalid' "$tmp/warn"
python3 - "$tmp" <<'PY'
import json
import sys
from pathlib import Path
root = Path(sys.argv[1])
assert json.loads((root / 'console').read_text())['schema_version'] == 2
records = [json.loads(s) for s in (root / "forward").read_text().splitlines()]
data = {(s['incident_id'], s['dry_run']): s for s in records if s['vm'] == 'vm'}
assert len(data) == 12 and len(records) == 14
for key in ['HEALTHY', 'SUSPECT', 'UNKNOWN', 'PROTECTED', 'HOST_DEGRADED', 'STORAGE_DEGRADED', 'QMP_DEGRADED', 'GUEST_UNRESPONSIVE']:
    rec = data['case-' + key, False]
    obs = rec['observations']['decision']
    assert rec['state'] == key and obs['details']['reason'] == 'case_' + key
    assert obs['elapsed_ms'] == 5003 and obs['details']['net_state'] == 'PROGRESS'
    assert obs['generation'].endswith(':71:201') and obs['policy_version'] == 'v3'
assert data['stopped', False]['state'] == 'HANG_CONFIRMED'
assert data['stopped', False]['action_result'] == 'stopped'
assert data['stopped', False]['observations']['verification']['details']['service_recovery'] == 'unverified'
assert data['held', False]['action_result'] == 'deferred'
assert data['held', False]['observations']['gate']['details']['reason'] == 'qmp_recovered'
assert data['recovered', False]['state'] == 'RECOVERED'
assert data['recovered', False]['action_result'] == 'stop_unconfirmed'
assert data['recovered', False]['stop_verified'] and data['recovered', False]['recovery_verified']
assert not data['stopped', False]['recovery_verified']
assert data['recovered', True]['action_result'] == 'dry_run'
assert not data['recovered', True]['stop_verified'] and not data['recovered', True]['recovery_verified']
assert all('generation' not in s['observations']['decision'] for s in records if s['vm'] != 'vm')
assert any(s['vm'] == 'legacy' and s['state'] == 'confirmed' for s in records)
PY
echo 'hangctl event replay smoke: ok'
