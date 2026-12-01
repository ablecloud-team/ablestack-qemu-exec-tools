#!/usr/bin/env bash
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
plan=215599e9-8044-4c1d-ab96-54aaba5c1223
other=342ef67d-d01b-4584-87bb-1b6df3119457
run=86eb9759-abdb-4f1f-9584-bfcf3e3d7a2f
cat > "$root/config" <<EOF
FTCTL_RUN_DIR="$root/run"
FTCTL_STATE_DIR="$root/state"
FTCTL_PROFILE_DIR="$root/profiles"
FTCTL_LOG_DIR="$root/log"
FTCTL_EVENTS_LOG="$root/log/events.log"
FTCTL_DR_TARGET_EXPORT_PERSIST_ROOT="$root/persistent"
EOF
cli() { bash "$repo/bin/ablestack_vm_ftctl.sh" "$@" --config "$root/config" --json; }
state() { jq -er .state; }

test "$(cli dr-retire-detached-plan --plan "$plan" --run "$run" --role target --dry-run | state)" = PENDING
test ! -e "$root/persistent/$plan"
test "$(cli dr-retire-detached-plan --plan "$other" --run "$run" --role target | state)" = RELEASED
other_before=$(sha256sum "$root/persistent/$other/"{ownership,release}.json)
test "$(cli dr-retire-detached-plan --plan "$plan" --run "$run" --role target | state)" = RELEASED
test "$(cli dr-retire-detached-plan --plan "$plan" --run "$run" --role target --dry-run | state)" = RELEASED
test "$(cli dr-retire-detached-plan --plan "$plan" --run "$run" --role target | jq -er .exportGeneration)" = 1
test "$(sha256sum "$root/persistent/$other/"{ownership,release}.json)" = "$other_before"
rc=0
cli dr-sync-resume --plan "$plan" --run "$run" --wait=true > "$root/stale.json" || rc=$?
test "$rc" = 120
jq -e '.error_code == "DR_WORKER_LEASE_LOST"' "$root/stale.json" >/dev/null
(
  source "$repo/lib/ftctl/dr_checkpoint.sh"
  ftctl_dr_ablestack_target_export_lock_path() { printf '%s/lock\n' "$root"; }
  ftctl_ensure_dir() { mkdir -p "$1"; }
  ftctl_dr_ablestack_export_manifest_path() { printf '%s/nonexistent-exports.json\n' "$root"; }
  ftctl_dr_ablestack_export_persist_profile_path() { printf '%s/nonexistent-profile.json\n' "$root"; }
  ftctl_dr_ablestack_export_persist_dir() { printf '%s/persistent/%s\n' "$root" "$1"; }
  python3() { printf '{"state":"COMMITTED"}\n'; }

  # A nonzero generation is compared with the durable owner file.
  owner="$root/persistent/$plan/ownership.json"
  artifact="$root/checkpoint-publication.json"
  jq -n --arg plan "$plan" --arg run "$run" \
    '{request:{planUuid:$plan,producerRunUuid:$run},exportGeneration:7}' > "$artifact"
  printf '{"generation":7,"operation":"START"}\n' > "$owner"
  test "$(ftctl_dr_checkpoint_publish_worker "$plan" "$artifact" | state)" = COMMITTED

  printf '{"generation":8,"operation":"START"}\n' > "$owner"
  rc=0
  ftctl_dr_checkpoint_publish_worker "$plan" "$artifact" > "$root/stale-owner.json" || rc=$?
  test "$rc" = 93
  jq -e '.error_code == "DR_CHECKPOINT_STALE_EXPORT_GENERATION"' "$root/stale-owner.json" >/dev/null

  printf '{"generation":7,"operation":"STOP"}\n' > "$owner"
  rc=0
  ftctl_dr_checkpoint_publish_worker "$plan" "$artifact" > "$root/revoked-owner.json" || rc=$?
  test "$rc" = 93
  jq -e '.error_code == "DR_CHECKPOINT_AUTHORITY_REVOKED"' "$root/revoked-owner.json" >/dev/null

  jq '.exportGeneration=0' "$artifact" > "$root/legacy-publication.json"
  rc=0
  ftctl_dr_checkpoint_publish_worker "$plan" "$root/legacy-publication.json" > "$root/revoked-legacy.json" || rc=$?
  test "$rc" = 93
  jq -e '.error_code == "DR_CHECKPOINT_AUTHORITY_REVOKED"' "$root/revoked-legacy.json" >/dev/null
)
echo 'Detached DR retirement smoke: PASS'
