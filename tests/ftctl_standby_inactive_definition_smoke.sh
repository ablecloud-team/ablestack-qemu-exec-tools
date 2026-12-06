#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
source "$root/lib/ftctl/standby.sh"

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
fixture_uuid=87f2b815-d3fb-4d66-9fcb-03b69dc06a12
FTCTL_PROFILE_MODE=ft
FTCTL_PROFILE_PROVISIONING_BACKEND=cloud-managed
FTCTL_PROFILE_PRIMARY_URI=qemu:///system
FTCTL_PROFILE_SECONDARY_URI=qemu+ssh://peer/system
FTCTL_DRY_RUN=0
printf '<domain><name>peer-vm</name><uuid>%s</uuid></domain>\n' "$fixture_uuid" > "$work/peer.xml"

ftctl_log_event() { :; }

ftctl_virsh() {
  local output_var=$2 error_var=$3 result_var=$4
  shift 5
  test "$1" = -c
  shift 2
  case "$1" in
    domuuid) printf -v "$output_var" '%s' "$fixture_uuid" ;;
    list) printf -v "$output_var" '%s' "$fixture_uuid" ;;
    domname) printf -v "$output_var" '%s' "$peer_name" ;;
    dominfo)
      printf -v "$output_var" 'State:          %s\nPersistent:     yes\nAutostart:      %s' "$peer_state" "$peer_autostart"
      ;;
    undefine)
      test "$2" = "$fixture_uuid" && test "$3" = --keep-nvram
      removed=yes
      ;;
    *) return 2 ;;
  esac
  printf -v "$error_var" ''
  printf -v "$result_var" '%s' 0
}

removed=no
peer_name=original-vm
peer_state='shut off'
peer_autostart=disable
ftctl_standby_clear_inactive_primary_definition original-vm "$work/peer.xml" peer-vm
test "$removed" = yes

removed=no
peer_state=running
! ftctl_standby_clear_inactive_primary_definition original-vm "$work/peer.xml" peer-vm
test "$removed" = no

peer_state='shut off'
peer_autostart=enable
! ftctl_standby_clear_inactive_primary_definition original-vm "$work/peer.xml" peer-vm
test "$removed" = no

peer_autostart=disable
peer_name=unrelated
! ftctl_standby_clear_inactive_primary_definition original-vm "$work/peer.xml" peer-vm
test "$removed" = no

peer_name=peer-vm
ftctl_standby_clear_inactive_primary_definition original-vm "$work/peer.xml" peer-vm
test "$removed" = no
echo 'standby UUID conflicts preserve running, autostarting, and unrelated definitions'
