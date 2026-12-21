#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/../lib/ftctl/xcolo.sh"
FTCTL_PROFILE_PRIMARY_URI=qemu:///system
FTCTL_PROFILE_PROVISIONING_BACKEND=cloud-managed FTCTL_DRY_RUN=0 FTCTL_PROFILE_MODE=ft
ftctl_xcolo_using_live_reprotection(){ return 1; }
ftctl_state_get(){
  case "$2" in xcolo_overlay_generation) echo protect-vm-123;; fencing_state) echo "$fence";; esac
}
ftctl_xcolo_query_colo_mode(){ printf -v "$3" '%s' "$actual"; }
ftctl_state_set(){ :; }
ftctl_log_event(){ :; }
ftctl_state_release_cloud_ft_runtime(){ ((++calls)); return "$failed"; }
ftctl_primary_activate_from_backup(){ exit 42; }
ftctl_virsh(){ exit 43; }
ftctl_standby_deactivate(){ exit 44; }
calls=0 failed=0 actual=secondary fence=clear
if ftctl_xcolo_recover_block_handshake_failure vm; then exit 1; fi
actual=none
if ftctl_xcolo_recover_block_handshake_failure vm; then exit 1; fi
actual=primary fence=vm-fenced
if ftctl_xcolo_recover_block_handshake_failure vm; then exit 1; fi
[[ $calls == 0 ]]
fence=clear failed=1
if ftctl_xcolo_recover_block_handshake_failure vm; then exit 1; fi
failed=0
ftctl_xcolo_recover_block_handshake_failure vm
[[ $calls == 2 ]]
echo "handshake recovery gates OK"
