#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
FTCTL_RUN_DIR="$TMP/run"
FTCTL_DR_CHECKPOINT_PERSIST_ROOT="$TMP/persistent"
FTCTL_DR_TARGET_EXPORT_PERSIST_ROOT="$TMP/exports"

source "$ROOT/lib/ftctl/state.sh"
source "$ROOT/lib/ftctl/dr_runtime.sh"
source "$ROOT/lib/ftctl/dr_scheduler.sh"
source "$ROOT/lib/ftctl/dr_ablestack.sh"
source "$ROOT/lib/ftctl/dr_source_migration.sh"
ftctl_ensure_dir() { mkdir -p -- "$1"; }
ftctl_now_iso8601() { printf '2026-12-07T00:00:00Z\n'; }
ftctl_log_event() { :; }

plan=migration-worker-plan
run=migration-run
source_vm=11111111-2222-3333-4444-555555555555
instance=i-2-341-VM
profile="$(ftctl_dr_runtime_profile_path "$plan")"
status="$(ftctl_dr_runtime_status_path "$plan")"
ack="$(ftctl_dr_scheduler_control_ack_path "$plan")"
baseline="$(ftctl_dr_ablestack_baseline_path "$plan" vda)"
artifact="$TMP/request.json"
point="ftctl:$plan:producer:4"
mkdir -p "$(dirname "$profile")" "$(dirname "$baseline")" "$(dirname "$ack")"
jq -n --arg vm "$source_vm" --arg name "$instance" '{source:{externalRef:$vm,instanceName:$name}}' > "$profile"
printf 'active_side=SOURCE\ncloud_authority_generation=7\nlatest_completed_checkpoint_ref=%s\n' "$point" > "$status"
generation="$(ftctl_dr_scheduler_control_set "$plan" pause migration-check pause-run false)"
printf 'generation=%s\nstate=PAUSED\ncycle_state=IDLE\nrequest_run_uuid=pause-run\n' "$generation" > "$ack"
printf 'ftctl-dr-baseline\n' > "$baseline"

jq -n --arg plan "$plan" --arg run "$run" --arg vm "$source_vm" --arg name "$instance" --arg point "$point" \
  '{planUuid:$plan,runUuid:$run,contractVersion:"dr-source-migration-v1",phase:"DRAINED",
    sourceVmUuid:$vm,sourceInstanceName:$name,authorityGeneration:7,checkpointRef:$point,
    pauseRunUuid:"pause-run",disks:[{device:"vda",sourcePath:"rbd:rbd/volume",sourceType:"rbd",sizeBytes:1024}]}' > "$artifact"

receipt="$(ftctl_dr_source_migration_check "$plan" "$run" "$artifact")"
jq -e --argjson generation "$generation" \
  '.ready and .evidence.controlGeneration==$generation and .evidence.rbdBaselines.vda=="ftctl-dr-baseline"' <<< "$receipt" >/dev/null

pending="$(ftctl_dr_checkpoint_pending_path "$plan")"
mkdir -p "$(dirname "$pending")"
printf '{}\n' > "$pending"
rc=0
result="$(ftctl_dr_source_migration_check "$plan" "$run" "$artifact")" || rc=$?
[[ "$rc" == 79 ]]
jq -e '.error_code=="DR_MIGRATION_WORKER_BUSY" and .retryable' <<< "$result" >/dev/null
rm -- "$pending"

jq --argjson receipt "$receipt" '.phase="RETIRE" | .worker=$receipt.evidence' "$artifact" > "$TMP/retire.json"
ftctl_dr_source_migration_check "$plan" "$run" "$TMP/retire.json" | jq -e '.ready and .evidence.retired' >/dev/null
[[ "$(ftctl_dr_scheduler_control_command "$plan")" == stop ]]
[[ "$(ftctl_dr_runtime_state_get_from_path "$status" latest_completed_checkpoint_ref)" == "$point" ]]
rc=0
ftctl_dr_scheduler_control_set "$plan" run stale-controller old-run false "$generation" >/dev/null || rc=$?
[[ "$rc" == 120 && "$(ftctl_dr_scheduler_control_command "$plan")" == stop ]]
# A canceled migration restores only the pause belonging to its own Run.
generation="$(ftctl_dr_scheduler_control_set "$plan" pause source-migration pause-run false)"
ftctl_dr_scheduler_active_worker_valid() { return 0; }
jq '.phase="ABORT" | .pauseRunUuid="stale-owner"' "$artifact" > "$TMP/abort-stale.json"
rc=0
result="$(ftctl_dr_source_migration_check "$plan" "$run" "$TMP/abort-stale.json")" || rc=$?
[[ "$rc" == 79 && "$(ftctl_dr_scheduler_control_command "$plan")" == pause ]]
jq -e '.error_code=="DR_MIGRATION_AUTHORITY_CHANGED"' <<< "$result" >/dev/null
jq '.phase="ABORT"' "$artifact" > "$TMP/abort.json"
ftctl_dr_source_migration_check "$plan" "$run" "$TMP/abort.json" | jq -e '.ready and .evidence.resumed' >/dev/null
[[ "$(ftctl_dr_scheduler_control_command "$plan")" == run ]]
[[ "$(ftctl_dr_runtime_state_get_from_path "$status" latest_completed_checkpoint_ref)" == "$point" ]]
echo 'FTCTL DR migration worker ownership smoke: PASS'
