#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
cd "$(dirname "$0")/.."
source lib/ftctl/xcolo.sh
FTCTL_PROFILE_SECONDARY_URI=peer-uri
FTCTL_REQUIRE_RELEASED_GRAPH=1
reuse_vm=vm reuse_peer=peer reuse_plan=plan reuse_from=protect-vm-old reuse_to=protect-vm-new
reuse_proof=expected reuse_records=records
declare -A facts=([xcolo_overlay_generation]=$reuse_to [xcolo_failback_from_generation]=$reuse_from
  [xcolo_failback_stage]=reprotect [active_side]=primary [xcolo_live_primary_attached]=yes)
ftctl_state_get() { printf '%s' "${facts[$2]-}"; }
ftctl_virsh() { printf -v "$2" %s "$running_peer"; }
ftctl_xcolo_cutback_rbd_proof() { echo "$observed"; }
ftctl_xcolo_rbd_commandline_backend() { echo krbd; }
running_peer=other
observed=expected
valid() { ftctl_xcolo_validate_cutback_reuse vm peer plan; }
valid
for key in "${!facts[@]}"; do
  old=${facts[$key]}
  facts[$key]=changed
  if valid; then echo "accepted changed $key";exit 1;fi
  facts[$key]=$old
done
if ftctl_xcolo_validate_cutback_reuse vm peer swapped;then exit 1;fi
if ftctl_xcolo_validate_cutback_reuse vm other plan;then exit 1;fi
running_peer=peer
if valid;then exit 1;fi
running_peer=other
observed=different
if valid;then exit 1;fi
observed=expected
if FTCTL_REQUIRE_RELEASED_GRAPH=0 valid;then exit 1;fi
valid
echo "cutback-only KRBD reuse guard PASS"
