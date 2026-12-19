#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source lib/ftctl/xcolo.sh
ftctl_xcolo_primary_listen_host() { echo 127.0.0.1; }
p=$(ftctl_xcolo_build_primary_qemu_args)
s=$(ftctl_xcolo_build_secondary_qemu_args)
p=$(ftctl_xcolo_qemu_args_append '-blockdev;primary' "$p")
s=$(ftctl_xcolo_secondary_args_with_disk_graph "$s" '-blockdev;secondary')
[[ $p == '-blockdev;primary;-S;'* && $p == *'colo-compare,'* ]]
[[ $s == *'filter-rewriter,'*';-blockdev;secondary;-incoming;defer' ]]
for args in "$p" "$s"; do
  for device in net scsi balloon serial; do
    [[ $(grep -Fo -- "-global;virtio-$device-pci.ioeventfd=off;" <<<"$args" | wc -l) == 1 ]]
  done
done
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export log="$tmp/log" PATH="$tmp:$PATH"
cat >"$tmp/systemctl" <<'MOCK'
#!/usr/bin/env bash
echo "$*" >>"$log"
case "$1" in
  is-enabled)
    if [[ $2 == "$MASK" ]]; then echo masked; exit 1; fi
    if [[ $2 == *.service ]]; then echo static; exit 0; fi
    if grep -q '^enable ' "$log"; then echo enabled; else echo disabled; exit 1; fi ;;
  is-active) exit "$FAIL" ;;
esac
MOCK
chmod +x "$tmp/systemctl"
sed "s|/run/systemd/system|$tmp/live|g" lib/ftctl/enable-reconcile.sh >"$tmp/run"
export MASK='' FAIL=0
bash "$tmp/run"
grep -qx 'enable ablestack-vm-ftctl.timer' "$log"
if grep -q '^start ' "$log"; then exit 1; fi
mkdir "$tmp/live"
bash "$tmp/run"
grep -qx 'start ablestack-vm-ftctl.timer' "$log"
for MASK in ablestack-vm-ftctl.timer ablestack-vm-ftctl.service; do
  : >"$log"
  bash "$tmp/run"
  if grep -Eq '^(enable|start) ' "$log"; then exit 1; fi
done
if MASK='' FAIL=1 bash "$tmp/run"; then exit 1; fi
echo 'PASS: COLO pair flags, disk and incoming order, offline, upgrade, masks, inactive timer'

# Run the timer dispatch with an in-memory state store and no hypervisor.
source lib/ftctl/orchestrator.sh
declare -A fixture=([mode]=ft [active_side]=primary [protection_state]=colo_running
  [transport_state]=mirroring [fencing_state]=clear [xcolo_failback_stage]=complete
  [secondary_vm_name]=peer [xcolo_overlay_generation]=protect-v-new
  [xcolo_failback_from_generation]=protect-v-old [xcolo_steady_state_gate]=pending)
ftctl_state_get() { echo "${fixture[$2]-}"; }
ftctl_state_set() { shift; local field; for field; do fixture[${field%%=*}]=${field#*=}; done; }
ftctl_state_needs_cloud_ft_recovery() { return 1; }
ftctl_profile_load_vm() { :; }
ftctl_profile_apply_cli() { :; }
ftctl_profile_validate() { :; }
ftctl_cluster_load() { :; }
ftctl_orchestrator_probe_peer() { printf -v "$2" localhost; }
ftctl_now_iso8601() { echo now; }
ftctl_log_event() { :; }
ftctl_xcolo_clear_runtime_pending_markers() { :; }
ftctl_xcolo_failback_pair_is_mirroring() { [[ $2 == peer ]]; }
ftctl_xcolo_validate_pair_runtime() { return "$validation"; }
ftctl_xcolo_seal_failback_retention() { sealed=yes; }
ftctl_xcolo_overlay_gc_generation_event() { collected=yes; }
sealed=no collected=no validation=10
if ftctl_xcolo_complete_cutback_reprotection v protect-v-new; then exit 1; fi
if ftctl_orchestrator_reconcile_one v; then exit 1; fi
[[ $sealed == no && $collected == no && ${fixture[xcolo_steady_state_gate]} == pending ]]
validation=0
ftctl_orchestrator_reconcile_one v
[[ ${fixture[xcolo_steady_state_gate]} == ok && $sealed == no && $collected == no ]]
ftctl_state_set v xcolo_steady_state_gate=pending protection_state=pairing transport_state=establishing xcolo_failback_stage=reprotect fencing_state=vm-fenced
if ftctl_xcolo_verify_cutback_generation v peer protect-v-stale; then exit 1; fi
ftctl_orchestrator_reconcile_one v
[[ ${fixture[xcolo_failback_stage]} == complete && ${fixture[fencing_state]} == clear && $sealed == yes && $collected == yes ]]
echo 'PASS: incomplete cutback, legacy repair, stale generation, timer completion'
