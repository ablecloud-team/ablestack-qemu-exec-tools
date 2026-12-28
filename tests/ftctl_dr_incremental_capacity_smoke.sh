#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/lib/ftctl/dr_nbd.sh"
source "$ROOT/lib/ftctl/dr_ablestack.sh"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
FTCTL_DR_NBD_DEVICE_START=16
FTCTL_DR_NBD_DEVICE_END=17
modprobe() { [[ "$1" == nbd ]] && touch "$tmp/module"; }
ftctl_dr_nbd_device_is_present() { [[ -e "$tmp/module" ]]; }
ftctl_dr_nbd_device_is_quarantined() { [[ "$1" == /dev/nbd17 && -e "$tmp/quarantine" ]]; }
ftctl_dr_nbd_device_is_free() { [[ "$1" == /dev/nbd16 || -e "$tmp/free" ]]; }
ftctl_dr_ablestack_qcow2_push_provider() { [[ -e "$tmp/qcow" ]]; }
ftctl_dr_ablestack_disk_map_path() { echo "$tmp/map"; }
ftctl_dr_ablestack_manifest_path() { echo "$tmp/manifest"; }
ftctl_dr_ablestack_checkpoint_path() { echo "$tmp/checkpoint"; }
ftctl_dr_checkpoint_pending_path() { echo "$tmp/pending"; }
ftctl_dr_checkpoint_enabled() { return 0; }
ftctl_dr_ablestack_prepare_cycle_disk_map() { :; }
ftctl_dr_ablestack_site_agent_transport_load() { :; }
ftctl_dr_ablestack_verify_disk_shape() { :; }
ftctl_dr_ablestack_site_agent_incremental_once() { touch "$tmp/incremental"; }
ftctl_dr_ablestack_full_seed_once() { printf '%s %s %s\n' "$7" "$8" "$9" > "$tmp/seed"; }
python3() {
    [[ "$1" == */dr_disk_shape.py && "$2" == begin ]] || return 1
    if [[ -f "$4" ]]; then echo reseed; else echo ready; fi
    touch "$4"
}
cycle() { ftctl_dr_ablestack_replication_cycle test-plan run profile 7 incremental >/dev/null; }
ftctl_dr_ablestack_check_incremental_capacity map FULL_SEED
touch "$tmp/qcow"
ftctl_dr_ablestack_check_incremental_capacity map incremental
[[ ! -e "$tmp/module" ]]
rm "$tmp/qcow"
rc=0
cycle || rc=$?
[[ "$rc" == 97 && -f "$tmp/module" && ! -e "$tmp/disk-shape-transfer.json" ]]
touch "$tmp/free" "$tmp/quarantine"
rc=0
cycle || rc=$?
[[ "$rc" == 97 && ! -e "$tmp/disk-shape-transfer.json" ]]
rm "$tmp/quarantine"
cycle
[[ -f "$tmp/incremental" && ! -e "$tmp/seed" ]]
# The prior attempt really entered the transfer, but never committed.
cycle
grep -qx 'CBT_INCREMENTAL FULL_SEED incomplete_disk_set' "$tmp/seed"
echo 'incremental capacity before transfer journal: PASS'
