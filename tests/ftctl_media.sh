#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
cd "$(dirname "$0")/.."
source lib/ftctl/xcolo.sh
FTCTL_LIB_BASE="$PWD/lib"
FTCTL_PROFILE_PROVISIONING_BACKEND=cloud-managed FTCTL_PROFILE_MODE=ft
vm=i-2-42-VM
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
xml=$dir/source.xml
ftctl_state_set() { echo "$2" > "$dir/error"; }
ftctl_log_event() { echo "$*" >> "$dir/events"; }
ftctl_blockcopy_remote_target_host_user() { printf -v "$1" localhost;printf -v "$2" root; }
ftctl_blockcopy_remote_exec() { bash -c "$6" || return 1; }
check() { ftctl_xcolo_check_media "$vm" "$xml" before_shutdown both; }
echo '<domain><devices><disk device="cdrom"/></devices></domain>' > "$xml"
check
test ! -f "$dir/events"
for iso in "$dir/$vm.iso" "$dir/user disk.iso"; do
  echo "<domain><devices><disk device='cdrom'><source file='$iso'/></disk></devices></domain>" > "$xml"
  if check; then exit 1;fi
  grep -q 'media_unavailable' "$dir/error"
  echo data > "$iso"
  check
done
ftctl_blockcopy_remote_exec() { return 1; }
if check;then exit 1;fi
ftctl_xcolo_check_media "$vm" "$xml" before_restore primary
if python3 lib/ftctl/xcolo_media.py peer "$vm" "[[\"$dir/$vm.iso\",5,\"wrong\",null]]" 2>/dev/null;then exit 1;fi
echo "media preflight passed"
