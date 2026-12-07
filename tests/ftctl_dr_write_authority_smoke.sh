#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="${FTCTL_LIBRARY_PATH:-$ROOT/lib/ftctl}"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT

FTCTL_RUN_DIR="$TMP/run"
FTCTL_DR_TARGET_EXPORT_PERSIST_ROOT="$TMP/persistent"
source "$LIB/state.sh"
source "$LIB/dr_runtime.sh"
source "$LIB/dr_scheduler.sh"
source "$LIB/dr_ablestack.sh"

ftctl_ensure_dir() { mkdir -p -- "$1"; }
ftctl_now_iso8601() { printf '2026-12-07T00:00:00Z\n'; }

plan=write-authority-test-plan
profile="$TMP/profile.json"
checkpoint="$TMP/checkpoint.json"
manifest="$TMP/manifest.json"
status="$(ftctl_dr_runtime_status_path "$plan")"
points="$(ftctl_dr_scheduler_restore_points_path "$plan")"
mkdir -p -- "$(dirname "$status")"
printf '%s\n' '{"state":"READY","targetDurableAt":"2026-12-07T00:00:00Z"}' > "$checkpoint"
printf '{}\n' > "$manifest"
jq -n --arg plan "$plan" '{planUuid:$plan, source:{provider:"ABLESTACK",externalRef:"source-vm"},target:{provider:"ABLESTACK"}}' > "$profile"
printf 'active_side=SOURCE\ncloud_authority_generation=7\nprogress=10\n' > "$status"
ftctl_dr_scheduler_floor_authority_sequence "$plan" 7 >/dev/null
ftctl_dr_scheduler_capture_write_fence "$plan" "$profile" 7
printf 'active_side=SOURCE\ncloud_authority_generation=7\nprogress=90\n' > "$status"
ftctl_dr_scheduler_append_restore_point "$points" "$plan" run-current 1 incremental ABLESTACK "$manifest" "$checkpoint"
jq -e '.producerRunUuid == "run-current" and .state == "READY"' "$points" >/dev/null
before="$(sha256sum "$points")"

# An in-flight worker with intact files must not publish after another
# authority takes over, including a Cloud role change at the same epoch.
printf 'active_side=TARGET\ncloud_authority_generation=7\n' > "$status"
rc=0
ftctl_dr_scheduler_append_restore_point "$points" "$plan" run-stale 2 incremental ABLESTACK "$manifest" "$checkpoint" || rc=$?
[[ "$rc" == 120 && "$(sha256sum "$points")" == "$before" ]]

printf 'active_side=SOURCE\ncloud_authority_generation=7\n' > "$status"
ftctl_dr_scheduler_floor_authority_sequence "$plan" 8 >/dev/null
rc=0
ftctl_dr_scheduler_next_authority_sequence "$plan" 7 >/dev/null || rc=$?
[[ "$rc" == 120 && "$(ftctl_dr_scheduler_current_authority_sequence "$plan")" == 8 ]]
rc=0
ftctl_dr_scheduler_append_restore_point "$points" "$plan" run-stale 2 incremental ABLESTACK "$manifest" "$checkpoint" || rc=$?
[[ "$rc" == 120 && "$(sha256sum "$points")" == "$before" ]]

# The current generation may publish once the VM binding is refreshed.
ftctl_dr_scheduler_capture_write_fence "$plan" "$profile" 8
jq '.source.externalRef = "different-vm"' "$profile" > "$profile.updated"
mv -- "$profile.updated" "$profile"
rc=0
ftctl_dr_scheduler_append_restore_point "$points" "$plan" run-remapped 2 incremental ABLESTACK "$manifest" "$checkpoint" || rc=$?
[[ "$rc" == 120 && "$(sha256sum "$points")" == "$before" ]]

ftctl_dr_scheduler_capture_write_fence "$plan" "$profile" 8
ftctl_dr_scheduler_append_restore_point "$points" "$plan" run-current-2 2 incremental ABLESTACK "$manifest" "$checkpoint"
[[ "$(wc -l < "$points")" == 2 ]]
# TARGET permits only the scheduler bound to the completed reprotect Run
# and the exact committed reverse profile. It never revives the forward lease.
[[ "$(ftctl_dr_scheduler_worker_write_role "$plan" "$profile" TARGET "" || printf %s "$?")" == 120 ]]
reverse="$TMP/reverse.json"
session="$(ftctl_dr_runtime_active_reprotect_session_path "$plan")"
mkdir -p "$(dirname "$session")"
jq '.runUuid = "reprotect-1" | .reverseOf.operation = "reprotect"' "$profile" > "$reverse"
jq -n --arg plan "$plan" --arg path "$reverse" '
  {planUuid:$plan, runUuid:"reprotect-1", operation:"reprotect", state:"READY",
   activeSide:"TARGET", reverseProfilePath:$path}
' > "$session"
cp "$reverse" "$profile"
ftctl_dr_scheduler_worker_write_role "$plan" "$profile" TARGET reprotect-1 >/dev/null
[[ "$(ftctl_dr_scheduler_worker_write_role "$plan" "$profile" TARGET reprotect-old || printf %s "$?")" == 120 ]]
[[ "$(ftctl_dr_scheduler_worker_write_role "$plan" "$profile" SOURCE reprotect-1 || printf %s "$?")" == 120 ]]
jq '.source.externalRef = "new-source-binding"' "$reverse" > "$profile"
[[ "$(ftctl_dr_scheduler_worker_write_role "$plan" "$profile" TARGET reprotect-1 || printf %s "$?")" == 120 ]]
echo 'FTCTL DR write authority publication smoke: PASS'
