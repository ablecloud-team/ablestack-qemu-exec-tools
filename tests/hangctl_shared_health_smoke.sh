#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
source "$repo/lib/hangctl/shared_health.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
HANGCTL_STATE_DIR=$work
export PATH="$work:$PATH" CALLS="$work/calls"
events=$work/shared-health/delays.json
cat > "$work/ceph" <<'STUB'
#!/usr/bin/env bash
set -eu
[[ "$*" == "status --format json" ]] || exit 1
echo query >> "$CALLS"
case "$CEPH_HEALTH" in
  healthy) echo '{"fsid":"test","health":{"status":"HEALTH_OK"}}' ;;
  slow) echo '{"fsid":"test","health":{"status":"HEALTH_WARN","checks":{"SLOW_OPS":{}}}}' ;;
  offline) echo 'internal_error_should_not_leak' >&2; exit 1 ;;
  malformed) echo 'sensitive_data' ;;
  mismatch) echo '{"fsid":"other","health":{"status":"HEALTH_OK"}}' ;;
  timeout) exec sleep 5 ;;
  *) exit 1 ;;
esac
STUB
chmod 700 "$work/ceph"
export CEPH_HEALTH=healthy
cluster=$(python3 -c 'import hashlib,json;print(hashlib.sha256(json.dumps(["test"]).encode()).hexdigest()[:16])')
pool=abcdef0011223344
other=ffffffffffffffff
one=11111111-1111-1111-1111-111111111111
two=22222222-2222-2222-2222-222222222222
three=33333333-3333-3333-3333-333333333333

check() {
  local uid=$1 expected=$5 detail=$6 pid=${7:-$$} start
  start=$(awk '{print $22}' "/proc/$pid/stat")
  HANGCTL_IO_STATE=$3 HANGCTL_POOL_ID=$4 HANGCTL_CLUSTER_ID=$cluster \
    hangctl_shared_health vm "$uid:$pid:$start" "$2" > "$work/result"
  if [[ "$HANGCTL_SHARED_STATE" != "$expected" || "$HANGCTL_SHARED_DETAIL" != *"$detail"* ]]; then
    echo "expected $* got $HANGCTL_SHARED_STATE $HANGCTL_SHARED_DETAIL" >&2
    exit 1
  fi
  [[ ! -s "$work/result" && "$HANGCTL_SHARED_DETAIL" != *sensitive* &&
     "$HANGCTL_SHARED_DETAIL" != *internal_error* ]]
}

check "$one" 0 OK "$pool" OK ceph_probe=not_checked
check "$one" 1 UNKNOWN none UNKNOWN storage_unverified
check "$one" 0 UNKNOWN none UNKNOWN storage_unverified
[[ ! -f "$CALLS" ]]
check "$one" 1 OK "$pool" OK ceph_probe=healthy
check "$one" 1 OK "$pool" OK host_delayed_vms=1
check "$one" 1 OK "$pool" OK host_delayed_vms=1 "$PPID"
check "$two" 1 OK "$other" HOST_DEGRADED host_delayed_vms=2
check "$two" 0 OK "$other" OK host_delayed_vms=1
# Expire the first VM without sleeping for the full observation window.
sed -i -E 's/"ms":[0-9]+/"ms":1/g' "$events"
check "$two" 1 OK "$pool" OK host_delayed_vms=1
check "$two" 0 OK "$pool" OK host_delayed_vms=0

check "$one" 0 STALLED "$pool" IO_STALLED pending_without_completion
check "$two" 0 STALLED "$pool" STORAGE_DEGRADED pool_stalled_vms=2
check "$three" 0 OK "$other" OK pool_stalled_vms=0
check "$three" 0 OK "$pool" STORAGE_DEGRADED pool_stalls
check "$two" 0 OK "$pool" OK pool_stalled_vms=1
check "$one" 0 OK "$pool" OK pool_stalled_vms=0
CEPH_HEALTH=slow check "$one" 1 OK "$pool" STORAGE_DEGRADED ceph_probe=degraded
CEPH_HEALTH=malformed check "$one" 1 OK "$pool" UNKNOWN ceph_probe=unavailable
CEPH_HEALTH=offline check "$one" 1 OK "$pool" UNKNOWN ceph_probe=unavailable
CEPH_HEALTH=mismatch check "$one" 1 OK "$pool" UNKNOWN ceph_probe=mismatch
CEPH_HEALTH=timeout check "$one" 1 OK "$pool" UNKNOWN ceph_probe=timeout
sed -i -E 's/"ticks":"[0-9]+"/"ticks":"1"/' "$events"
check "$two" 1 OK "$pool" OK host_delayed_vms=1
sed -i -E 's/"boot":"[^"]+"/"boot":"previous"/' "$events"
check "$one" 1 OK "$pool" OK host_delayed_vms=1
printf invalid > "$events"
check "$one" 1 OK "$pool" UNKNOWN observation_failed
echo 'PASS scoped host and pool guards, generations, expiry and read-only Ceph failures'
