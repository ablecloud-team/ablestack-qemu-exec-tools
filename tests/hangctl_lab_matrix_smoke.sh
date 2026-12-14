#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Replay the external Mold -> hangctl handoff without a kubeconfig, libvirt
# daemon, host VM or permission to execute recovery.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
for lib in common config logging policy worker; do
  # shellcheck source=/dev/null
  source "$repo/lib/hangctl/$lib.sh"
done
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
umask 077
hangctl_config_init_defaults
HANGCTL_CONFIG_PATH="$tmp/host.conf"
HANGCTL_POLICY_DIR="$tmp/policies"
HANGCTL_STATE_DIR="$tmp/state"
HANGCTL_WORKER_DIR="$tmp/worker"
HANGCTL_EVENTS_LOG="$tmp/events.log"
export HANGCTL_AUTO_RECOVERY_ENABLED=1
export HANGCTL_SAMPLE_MAX_AGE_SEC=90
export HANGCTL_WORKER_MAX_AGE_SEC=30
mkdir "$HANGCTL_POLICY_DIR" "$HANGCTL_STATE_DIR" "$HANGCTL_WORKER_DIR"
touch "$HANGCTL_CONFIG_PATH"

# Control wall and monotonic time independently at the interpreter boundary.
export wall=1800000000 tick=1000
timeout() {
  [[ "$4 $5 $6" == 'python3 -I -' ]] || return 1
  shift 6
  python3 -I -c '
import sys, os, time
time.time = lambda: int(os.environ["wall"])
time.monotonic_ns = lambda: int(os.environ["tick"]) * 10**9
exec(compile(sys.stdin.read(), "lab-matrix", "exec"))
' "$@"
}

vm=i-2-81-VM
id=11111111-1111-1111-1111-111111111111
identity=$id:12:345
boot=$(cat /proc/sys/kernel/random/boot_id)
cluster=22222222-2222-2222-2222-222222222222
node=33333333-3333-3333-3333-333333333333
lease=44444444-4444-4444-4444-444444444444
record="$HANGCTL_WORKER_DIR/$id.json"
cat > "$tmp/candidate" <<JSON
{
  "version":"first","mode":"auto","type":"worker","vm_uuid":"$id",
  "identity":"$identity","host_boot_id":"$boot","expires_at":1800003600,
  "worker":{"cluster_uid":"$cluster","node_uid":"$node","node_name":"worker-06"}
}
JSON
hangctl_publish_policy "$vm" "$identity" "$tmp/candidate" > /dev/null
hangctl_resolve_policy "$vm" "$identity"
[[ "$HANGCTL_EFFECTIVE_MODE" == auto && "$HANGCTL_EFFECTIVE_WINDOW" == 120 ]]

renewal='2026-01-01T00:00:01.123456Z'
observe() {
  local status=${1:-ok}
  cat > "$tmp/next" <<JSON
{
  "vm_uuid":"$id","identity":"$identity","host_boot_id":"$boot",
  "policy_version":"$HANGCTL_POLICY_VERSION","cluster_uid":"$cluster",
  "node_uid":"$node","node_name":"worker-06","observed_ms":${tick}000,
  "status":"$status","lease_uid":"$lease","duration_sec":40,
  "renewal":"$renewal","ready":"True","ready_transition":"2025-12-01T01:00:00Z"
}
JSON
  mv "$tmp/next" "$record"
}

expect() {
  hangctl_sample_worker "$vm" "$identity"
  [[ "$HANGCTL_WORKER_STATE" == "$1" && "$HANGCTL_WORKER_DETAIL" == *"worker_reason=$2"* ]] || {
    echo "Expected $1 $2 at $tick, observed $HANGCTL_WORKER_STATE $HANGCTL_WORKER_DETAIL" >&2
    exit 1
  }
  hangctl_log_event detect vm.worker ok "$vm" '' '' \
    "worker_state=$HANGCTL_WORKER_STATE worker_sample_id=$HANGCTL_WORKER_SAMPLE_ID $HANGCTL_WORKER_DETAIL"
}

observe; expect UNKNOWN baseline
tick=1005; renewal='2026-01-01T00:00:02.123456Z'
observe; expect PROGRESS renewed
tick=1065; wall=1799996400
observe; expect UNKNOWN awaiting_renewal
tick=1124; observe; expect UNKNOWN awaiting_renewal
tick=1125; observe; expect STALE renewal_lost
previous=$HANGCTL_WORKER_SAMPLE_ID
expect UNKNOWN duplicate
[[ "$previous" == "$HANGCTL_WORKER_SAMPLE_ID" ]]
tick=1130; observe; expect STALE renewal_lost
[[ "$previous" != "$HANGCTL_WORKER_SAMPLE_ID" ]]

# A fresh file after an observation gap cannot inherit time spent blind.
tick=1221; observe; expect UNKNOWN sample_gap
tick=1281; observe; expect UNKNOWN awaiting_renewal
tick=1282; observe maintenance; expect PROTECTED maintenance
tick=1283; observe; expect UNKNOWN baseline
tick=1284; renewal='2026-01-01T00:00:03Z'; observe; expect PROGRESS renewed
tick=1285; observe access_denied; expect UNKNOWN access_denied
tick=1286; observe; expect UNKNOWN baseline
tick=1317; expect UNKNOWN provider_stale

# Malformed, duplicate, partially published or stale bindings fail closed.
observe
sed -i 's/"status":"ok"/"status":"ok","status":"invalid-secret"/' "$record"
expect UNKNOWN duplicate_key
printf '{"status":"ok"' > "$record"; expect UNKNOWN observation_invalid
observe; expect UNKNOWN baseline
old_version=$HANGCTL_POLICY_VERSION
hangctl_publish_policy "$vm" "$identity" "$tmp/candidate" > /dev/null
hangctl_resolve_policy "$vm" "$identity"
[[ "$HANGCTL_POLICY_VERSION" != "$old_version" ]]
expect UNKNOWN identity_changed
observe; expect UNKNOWN baseline
hangctl_resolve_policy "$vm" "$id:12:346"
[[ "$HANGCTL_EFFECTIVE_MODE" == observe && "$HANGCTL_WORKER_REQUIRED" == 0 ]]
wall=1800003600
hangctl_resolve_policy "$vm" "$identity"
[[ "$HANGCTL_EFFECTIVE_MODE" == observe && "$HANGCTL_POLICY_DETAIL" == *policy_reason=expired* ]]
python3 -I - "$HANGCTL_EVENTS_LOG" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    events = [json.loads(line) for line in f]
assert all(e["event"] == "vm.worker" for e in events)
assert all("invalid-secret" not in str(e) for e in events)
assert sum(e["details"]["worker_state"] == "STALE" for e in events) == 2
PY
echo 'PASS policy/worker handoff, immutable sample IDs, time changes, gaps and JSONL'

# During a confirmed incident the same fresh, previously verified STALE
# observation may veto an action, but it must not count as a new sample.
for lib in state_cache focus timeline liveness actions libvirt_wrap; do
  # shellcheck source=/dev/null
  source "$repo/lib/hangctl/$lib.sh"
done
HANGCTL_OPERATION_ROOT=$tmp/operations
mkdir -m 0700 "$HANGCTL_OPERATION_ROOT" "$HANGCTL_OPERATION_ROOT/locks" "$HANGCTL_OPERATION_ROOT/$id"
# shellcheck disable=SC2034 # Lock ownership inputs to libvirt_wrap.sh.
HANGCTL_OPERATION_LOCK_OWNER=$BASHPID HANGCTL_OPERATION_LOCK_UUID=$id
exec {HANGCTL_OPERATION_LOCK_FD}>>"$HANGCTL_OPERATION_ROOT/locks/$id.lock"
flock -nx "$HANGCTL_OPERATION_LOCK_FD"
# shellcheck disable=SC2034 # Deterministic inputs to liveness.sh and actions.sh.
HANGCTL_QMP_MS=5000 HANGCTL_DUMP_ENABLE=0
hangctl_mono_sec() { echo "$tick"; }
hangctl_guest_still_stopped() { [[ "$HANGCTL_CPU_STATE" == STOPPED ]]; }
hangctl_probe_operation() { printf -v "$2" NONE; printf -v "$3" OK; printf -v "$4" running; }
hangctl_classify_protection() { echo NONE; }
hangctl_ftctl_guard_should_skip_action() { return 1; }
hangctl_qemu_identity() { echo "$id:12:345"; }
hangctl_probe_qmp_query_status() { printf -v "$2" ''; printf -v "$3" 143; }
hangctl_collect_evidence_pre_action() { :; }
hangctl_original_process_gone() { [[ "$sent" == 1 && "$scenario" == success ]]; }
hangctl_virsh() {
  case "$*" in
    *destroy*)
      sent=$((sent+1))
      if [[ "$scenario" == timeout ]]; then printf -v "$4" 143; else printf -v "$4" 0; fi ;;
    *domstate*) printf -v "$2" 'shut off'; printf -v "$4" 0 ;;
    *) echo 'unexpected virsh' >&2; exit 1 ;;
  esac
}
# shellcheck disable=SC2034 # Simulated output variables for the real detector.
hangctl_sample_guest() {
  HANGCTL_CPU_STATE=STOPPED HANGCTL_QGA_STATE=ABSENT HANGCTL_GUEST_DETAIL=qga_prior=0
}
# shellcheck disable=SC2034 # Simulated output variables for the real detector.
hangctl_sample_activity() {
  HANGCTL_NET_STATE=NO_PROGRESS HANGCTL_DISK_STATE=NO_PROGRESS HANGCTL_DISK_AUX=0 HANGCTL_ACTIVITY_DETAIL=''
}
# shellcheck disable=SC2034 # Simulated output variables for the real detector.
hangctl_shared_health() {
  HANGCTL_SHARED_STATE=OK HANGCTL_SHARED_DETAIL=''
  # Inject a change after the worker read but before the final admission.
  [[ "${HANGCTL_ACTION_PHASE:-}" == destroy ]] || return 0
  case "$scenario" in
    renewed) tick=2266; renewal='2026-01-01T00:00:05Z'; observe ;;
    drain) tick=2266; observe drain ;;
    unavailable) tick=2266; observe api_unavailable ;;
    expired) tick=2296 ;;
    late_lease) touch "$HANGCTL_OPERATION_ROOT/$id/pending" ;;
  esac
}
hangctl_log_event() {
  if [[ "$2" == action.gate && "$7" == *phase=destroy* && "$scenario" == log_failure ]]; then
    return 1
  fi
  return 0
}
evaluate() { hangctl_liveness_evaluate "$vm" "$identity" running '' 143 1; }
wall=1800000000
scenario=seed
sent=0
hangctl_resolve_policy "$vm" "$identity"
seed=$HANGCTL_STATE_DIR
hangctl_clear_liveness "$vm"
tick=2000; observe; evaluate
renewal='2026-01-01T00:00:04Z'
for tick in 2005 2065 2125 2185 2245 2255; do observe; evaluate; done
[[ "$sent" == 0 && "$HANGCTL_CONFIRMATIONS" == 2 ]]
for scenario in success renewed drain expired unavailable late_lease log_failure timeout; do
  HANGCTL_STATE_DIR="$tmp/$scenario"
  mkdir -m 700 "$HANGCTL_STATE_DIR"
  cp "$seed/$vm.worker" "$seed/$vm.liveness" "$HANGCTL_STATE_DIR/"
  claim="$HANGCTL_STATE_DIR/$vm.recovery"
  HANGCTL_ACTION_PHASE=''
  sent=0
  renewal='2026-01-01T00:00:04Z'
  tick=2265; observe
  rc=0; evaluate || rc=$?
  [[ "$HANGCTL_CONFIRMATIONS" == 3 ]]
  case "$scenario" in
    success)
      [[ "$rc" == 0 && "$sent" == 1 && "$(< "$claim")" == *' stopped' ]] ;;
    timeout)
      [[ "$rc" != 0 && "$sent" == 1 && "$(< "$claim")" == *' stop_unconfirmed' ]]
      tick=2275; observe; evaluate
      [[ "$sent" == 1 && "$(< "$claim")" == *' stop_unconfirmed' ]] ;;
    *)
      [[ "$sent" == 0 && ! -e "$claim" && "$HANGCTL_ACTION_RESULT" == deferred ]]
      if [[ "$scenario" == late_lease ]]; then rm "$HANGCTL_OPERATION_ROOT/$id/pending"; fi ;;
  esac
done
# Uncertain commands must survive rechecks, even if a subsequent gate
# encounters an unrelated late veto in the same VM state directory.
export HANGCTL_DECISION_SEC=2265
for claim_data in "2265 other pending" "2265 denied stop_unconfirmed" "2264 denied pending" $'2265 denied pending\ncorrupt'; do
  printf '%s %s %s\n' "$HANGCTL_BOOT_ID" "$identity" "$claim_data" > "$claim"
  if hangctl_release_unsent_claim "$vm" denied "$identity"; then exit 1; fi
  [[ -f "$claim" ]]
done
echo 'PASS distinct confirmations, worker veto on final admission, unsent release and ambiguous command retention'
