#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

ftctl_xcolo_authority_error() {
  local vm="$1" reason="$2" stage="${3:-failback}"
  [[ "$reason" =~ ^[a-z0-9_]{1,80}$ ]] || reason=invalid_promotion_evidence
  ftctl_state_set "$vm" "last_error=xcolo_$reason"
  ftctl_log_event "$stage" "xcolo.$stage.authority" fail "$vm" "" "reason=$reason stage=authority"
  return 1
}

# Run promotion under the existing peer lock, including its live generation
# check and durable receipt. The source remains boot-fenced until cutback.
ftctl_xcolo_manual_promote() {
  local vm="$1" secondary="$2" generation backup request peer user out="" err="" rc=0 reason
  generation="$(ftctl_state_get "$vm" xcolo_overlay_generation || true)"
  backup="$(ftctl_inventory_xml_backup_path "$vm")/primary.xml"
  ftctl_blockcopy_remote_target_host_user peer user || return 1
  if ! request="$(python3 "${BASH_SOURCE[0]%/*}/xcolo_manual.py" prepare "$vm" "$secondary" "$generation" "$backup")"; then
    ftctl_xcolo_authority_error "$vm" "$request" failover
    return 1
  fi
  ftctl_state_set "$vm" "xcolo_manual_generation=$generation"
  ftctl_blockcopy_remote_exec "$peer" "$user" out err rc "set -eu
umask 077
file=\$(mktemp /run/ablestack-vm-ftctl/manual.XXXXXXXX)
trap 'rm -f -- \"\$file\"' EXIT
printf '%s' $(printf '%q' "$request") >\"\$file\"
/usr/local/bin/ablestack_vm_ftctl promote-secondary --vm $(printf '%q' "$secondary") --promotion-request \"\$file\" --json" || true
  if [[ "$rc" != 0 ]] || ! jq -e --arg op "$(jq -r .operation_id <<<"$request")" \
       '.result=="ok" and .operation_id==$op and .active_side=="secondary"' <<< "$out" >/dev/null; then
    reason="$(jq -r '.reason // "peer_promotion_unconfirmed"' <<<"$out" 2>/dev/null || true)"
    ftctl_xcolo_authority_error "$vm" "${reason:-peer_promotion_unconfirmed}" failover
    return 1
  fi
  ftctl_log_event failover xcolo.manual_promotion ok "$vm" "" "generation=$generation secondary=$secondary"
}

ftctl_xcolo_check_manual_receipt() {
  local vm="$1" secondary="$2" generation="$3" uuid="$4" record="$5" host="$6" user="$7"
  local reason out="" err="" rc=0
  if [[ "$(ftctl_state_get "$vm" fencing_state 2>/dev/null || true)" == manual-fenced ]]; then
    ftctl_xcolo_authority_error "$vm" manual_clear_required
    return 1
  fi
  if ! reason="$(python3 "${BASH_SOURCE[0]%/*}/xcolo_manual.py" verify "$vm" "$secondary" "$generation" "$uuid" <<<"$record")"; then
    ftctl_xcolo_authority_error "$vm" "$reason"
    return 1
  fi
  ftctl_blockcopy_remote_exec "$host" "$user" out err rc \
    "cd /usr/local/lib/ablestack-qemu-exec-tools/ftctl && python3 - $(printf '%q' "$secondary") <<'PY'
import json, sys
from xcolo_release import Domain, process_identity
domain = Domain('qemu:///system', sys.argv[1])
if domain.qmp('query-status').get('running') is not True:
    sys.exit(1)
print(json.dumps(process_identity(domain)))
PY" || true
  : "${err}"
  if [[ "$rc" != 0 ]] || ! jq -e --argjson peer "$out" '.secondary_process==$peer' <<< "$record" >/dev/null 2>&1; then
    ftctl_xcolo_authority_error "$vm" promoted_process_mismatch
    return 1
  fi
}
