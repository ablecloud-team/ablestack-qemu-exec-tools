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
echo 'Detached DR retirement smoke: PASS'
