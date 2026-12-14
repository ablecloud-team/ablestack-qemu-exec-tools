#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
source "$repo/lib/hangctl/policy.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
HANGCTL_POLICY_DIR=$tmp/policy
mkdir -m 700 "$HANGCTL_POLICY_DIR"
HANGCTL_AUTO_RECOVERY_ENABLED=1
HANGCTL_DRY_RUN=0
HANGCTL_CONFIRM_WINDOW_SEC=120
boot=$(cat /proc/sys/kernel/random/boot_id)
vm=i-2-81-VM
uuid=00000000-1234-1234-1234-012345678901
other=00000000-1234-1234-1234-012345678902
offer=00000000-1234-1234-1234-012345678903
identity=$uuid:42:1234
file=$HANGCTL_POLICY_DIR/vm-$uuid.json
expires=$(($(date +%s)+1200))
base="\"version\":\"v1\",\"host_boot_id\":\"$boot\",\"expires_at\":$expires"
candidate=$tmp/candidate.json
umask 077
write_vm() {
  printf '{"vm_uuid":"%s","identity":"%s:42:1234",%s,%s}\n' "$1" "$1" "$base" "$2" > "$candidate"
}
fail() { echo "FAIL: $* $HANGCTL_POLICY_DETAIL" >&2; exit 1; }
resolve() {
  hangctl_resolve_policy "$vm" "${4:-$identity}"
  [[ "$HANGCTL_EFFECTIVE_MODE $HANGCTL_EFFECTIVE_WINDOW" == "$1 $2" &&
     "$HANGCTL_POLICY_DETAIL" == *"policy_reason=$3"* &&
     "$HANGCTL_POLICY_VERSION" =~ ^[0-9a-f]{64}$ ]] || fail "expected $*"
}

resolve observe 300 missing
for type in idle standard large; do
  write_vm "$uuid" "\"mode\":\"auto\",\"type\":\"$type\""
  hangctl_publish_policy "$vm" "$identity" "$candidate" >/dev/null
  window=120
  [[ "$type" != large ]] || window=300
  resolve auto "$window" vm
  [[ "$HANGCTL_WORKER_REQUIRED" == 0 && "$HANGCTL_EFFECTIVE_TYPE" == "$type" ]]
done
version=$HANGCTL_POLICY_VERSION
HANGCTL_DRY_RUN=1
resolve observe 300 dry_run
[[ "$HANGCTL_REQUESTED_MODE" == auto && "$HANGCTL_POLICY_VERSION" != "$version" ]]
HANGCTL_DRY_RUN=0
HANGCTL_AUTO_RECOVERY_ENABLED=0
resolve observe 300 global_disabled
[[ "$HANGCTL_POLICY_VERSION" != "$version" ]]
HANGCTL_AUTO_RECOVERY_ENABLED=1
resolve observe 300 generation_mismatch "$uuid:43:4321"
hangctl_policy_status "$vm" "$identity" | grep -q "policy_version=$version"
hangctl_publish_policy "$vm" "$identity" "$candidate" >/dev/null
resolve auto 300 vm
[[ "$HANGCTL_POLICY_VERSION" != "$version" ]] || fail 'stale approval survived republication'
version=$HANGCTL_POLICY_VERSION

# An invalid candidate cannot replace the last good file. Reading an invalid
# installed record directly must never fall back to a cached approval.
for bad in '"mode":"auto","type":"other"' '"mode":"auto","type":"worker"' \
           '"mode":"auto","mode":"auto","type":"large"' '"mode":"auto","type":"large","window_sec":true'; do
  write_vm "$uuid" "$bad"
  if hangctl_publish_policy "$vm" "$identity" "$candidate" >/dev/null 2>&1; then fail 'bad candidate'; fi
  resolve auto 300 vm
  [[ "$HANGCTL_POLICY_VERSION" == "$version" ]]
done
sed -i "s/$expires/1/" "$file"
resolve observe 300 expired
echo '{"type":"not-trusted"' > "$file"
resolve observe 300 invalid
rm "$file"
ln -s "$candidate" "$file"
resolve observe 300 invalid
rm "$file"
write_vm "$uuid" '"mode":"auto","type":"standard"'
cp "$candidate" "$file"
chmod 0644 "$file"
resolve observe 300 unsafe_file
chmod 600 "$file"
chmod 0777 "$HANGCTL_POLICY_DIR"
resolve observe 300 unsafe_directory
chmod 0700 "$HANGCTL_POLICY_DIR"

# An unrelated VM's operator override does not invalidate this generation.
write_vm "$other" '"mode":"auto","type":"idle"'
hangctl_publish_policy peer "$other:42:1234" "$candidate" >/dev/null
hangctl_resolve_policy peer "$other:42:1234"
peer_version=$HANGCTL_POLICY_VERSION
write_vm "$uuid" "\"offering_uuid\":\"$offer\""
if hangctl_publish_policy "$vm" "$identity" "$candidate" >/dev/null 2>&1; then fail 'missing offering'; fi
offering() {
  printf '{"version":"%s","expires_at":%s,"offering_uuid":"%s","mode":"%s","type":"large"}\n' \
    "$1" "$expires" "$offer" "$2" > "$tmp/offering.json"
  hangctl_publish_offering_policy "$offer" "$tmp/offering.json"
}
offering r1 auto
hangctl_publish_policy "$vm" "$identity" "$candidate" >/dev/null
resolve auto 300 offering
version=$HANGCTL_POLICY_VERSION
offering r2 observe
resolve observe 300 offering
[[ "$HANGCTL_POLICY_VERSION" != "$version" ]]
write_vm "$uuid" "\"offering_uuid\":\"$offer\",\"mode\":\"auto\""
if hangctl_publish_policy "$vm" "$identity" "$candidate" >/dev/null 2>&1; then fail 'broader than offering'; fi
offering r3 auto
write_vm "$uuid" "\"offering_uuid\":\"$offer\",\"mode\":\"manual\",\"window_sec\":600"
hangctl_publish_policy "$vm" "$identity" "$candidate" >/dev/null
resolve manual 600 vm
hangctl_resolve_policy peer "$other:42:1234"
[[ "$peer_version" == "$HANGCTL_POLICY_VERSION" && "$HANGCTL_EFFECTIVE_MODE" == auto ]]
# The scan owns the configuration it loaded, including its initial revision.
# Never source a replacement during a policy recheck.
source "$repo/lib/hangctl/config.sh"
hangctl_config_init_defaults
[[ "$HANGCTL_AUTO_RECOVERY_ENABLED" == 0 && "$HANGCTL_WORKER_MAX_AGE_SEC" == 30 ]]
[[ "$HANGCTL_POLICY_DIR" == /etc/ablestack/hangctl-policies ]]
[[ "$HANGCTL_WORKER_DIR" == /run/ablestack-vm-hangctl/workers ]]
cfg="$tmp/host.conf"
cat > "$cfg" <<EOF
HANGCTL_POLICY_DIR="$tmp/policy"
HANGCTL_AUTO_RECOVERY_ENABLED=1
HANGCTL_DRY_RUN=0
EOF
cp "$cfg" "$tmp/original"
hangctl_config_load_effective "$cfg" '' '' scan
resolve auto 120 vm "$other:42:1234"
version=$HANGCTL_POLICY_VERSION
printf 'HANGCTL_AUTO_RECOVERY_ENABLED=0\ntouch "%s/unexpected"\n' "$tmp" > "$tmp/new"
mv "$tmp/new" "$cfg"
resolve observe 300 global_config_changed "$other:42:1234"
[[ ! -e "$tmp/unexpected" && "$HANGCTL_POLICY_VERSION" != "$version" ]]
if hangctl_config_is_current; then fail 'replacement not detected'; fi
cp "$tmp/original" "$cfg"
resolve observe 300 global_config_changed "$other:42:1234"
hangctl_config_load_effective "$cfg" '' '' scan
resolve auto 120 vm "$other:42:1234"
[[ "$HANGCTL_POLICY_VERSION" != "$version" ]] || fail 'identical rollback revived approval'
echo HANGCTL_DRY_RUN=1 >> "$cfg"
resolve observe 300 global_config_changed "$other:42:1234"
hangctl_config_load_effective "$cfg" '' '' scan
resolve observe 120 dry_run "$other:42:1234"
rm "$cfg"
resolve observe 300 global_config_changed "$other:42:1234"
hangctl_config_load_effective "$cfg" '' '' scan
[[ "$HANGCTL_AUTO_RECOVERY_ENABLED" == 0 ]]
for invalid in HANGCTL_AUTO_RECOVERY_ENABLED=yes HANGCTL_WORKER_MAX_AGE_SEC=0; do
  echo "$invalid" > "$cfg"
  if hangctl_config_load_effective "$cfg" '' '' scan 2>/dev/null; then fail "accepted $invalid"; fi
done
echo 'PASS policy binding, precedence, global revocation, rollback, invalid files and migration'
