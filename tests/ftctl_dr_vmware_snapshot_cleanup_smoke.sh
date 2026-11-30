#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

# shellcheck source=../lib/ftctl/dr_vmware_mover.sh
source "${ROOT}/lib/ftctl/dr_vmware_mover.sh"

mkdir -p "${TMP}/logs"
printf 'secret\n' > "${TMP}/password"
export QA_GOVC_DIR="${TMP}"
cat > "${TMP}/govc" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
dir="${QA_GOVC_DIR}"
printf '%s\n' "$*" >> "${dir}/govc.calls"
case "$1 $2" in
  'object.collect -json')
    if [[ -s "${dir}/inventory.error" ]]; then
      cat "${dir}/inventory.error" >&2
      exit 1
    fi
    if [[ -f "${dir}/invalid" ]]; then
      printf '%s\n' '{}'
      exit 0
    fi
    tree=null
    if [[ -f "${dir}/snapshot-present" ]]; then
      children='[]'
      if [[ -s "${dir}/child-name" ]]; then
        children="$(jq -nc --arg name "$(cat "${dir}/child-name")" \
          '[{name:$name,snapshot:{value:"snapshot-43"}}]')"
      fi
      tree="$(jq -nc --argjson children "${children}" \
        '{_value:[{name:"ftctl-dr-old-run-cycle-8",snapshot:{value:"snapshot-42"},childSnapshotList:$children}]}')"
    fi
    jq -nc --argjson tree "${tree}" '[{name:"snapshot.rootSnapshotList",val:$tree}]'
    ;;
  'snapshot.create -vm')
    cat "${dir}/create.error" >&2
    exit 1
    ;;
  'snapshot.remove -vm')
    [[ "${4-}" == '-r=false' ]]
    if [[ -s "${dir}/remove.error" ]]; then
      cat "${dir}/remove.error" >&2
      exit 1
    fi
    case "${5-}" in
      snapshot-43) rm -f "${dir}/child-name" ;;
      snapshot-42) rm -f "${dir}/snapshot-present" ;;
      *) exit 1 ;;
    esac
    ;;
  *) exit 1 ;;
esac
EOF
chmod +x "${TMP}/govc"

FTCTL_DR_VMWARE_MOVER_LOG_DIR="${TMP}/logs"
FTCTL_DR_SOURCE_SNAPSHOT_STATUS_PATH="${TMP}/source-snapshot.json"
govc_args=("${TMP}/govc" '10.10.21.10' 'administrator' "${TMP}/password" false)

seed_pending() {
  : > "${TMP}/govc.calls"
  jq -n --arg ref "${1-snapshot-42}" --arg name "${2-next-cycle-wrong-name}" \
    '{cleanupRequired:true,lifecycleState:"CLEANUP_FAILED",vmRef:"vm-1",lastSnapshotName:$name,lastSnapshotRef:$ref}' \
    > "${FTCTL_DR_SOURCE_SNAPSHOT_STATUS_PATH}"
}

check_failure() {
  local expected="$1" rc=0
  ftctl_vmware_mover_cleanup_pending_snapshot "${govc_args[@]}" || rc=$?
  [[ "${rc}" == 99 ]]
  jq -e --arg expected "${expected}" '(.cleanupErrorCode == $expected) and .cleanupRetryable
    and .cleanupRequired and .lifecycleState == "CLEANUP_FAILED" and .lastSnapshotRef == "snapshot-42"' \
    "${FTCTL_DR_SOURCE_SNAPSHOT_STATUS_PATH}" >/dev/null
}

touch "${TMP}/snapshot-present"
printf '%s\n' 'operator-owned' > "${TMP}/child-name"
seed_pending
rc=0
ftctl_vmware_mover_create_run_snapshot "${govc_args[@]}" 'vm-1' 'ftctl-dr-new-run-cycle-9' || rc=$?
[[ "${rc}" == 99 ]]
check_failure DR_VMWARE_SNAPSHOT_OWNERSHIP_CONFLICT
! grep -q -E '^snapshot\.(remove|create)' "${TMP}/govc.calls"
[[ "$(cat "${TMP}/child-name")" == 'operator-owned' ]]

rm -f "${TMP}/child-name"
check_failure_from_inventory() {
  printf '%s\n' "$1" > "${TMP}/inventory.error"
  seed_pending
  check_failure "$2"
  ! grep -q '^snapshot.remove' "${TMP}/govc.calls"
  rm -f "${TMP}/inventory.error"
}
check_failure_from_inventory 'dial tcp: connection refused' DR_SOURCE_SITE_UNAVAILABLE
check_failure_from_inventory 'ServerFaultCode: NoPermission' DR_VMWARE_SNAPSHOT_ACCESS_DENIED
touch "${TMP}/invalid"
check_failure DR_VMWARE_SNAPSHOT_CLEANUP_FAILED
rm -f "${TMP}/invalid"

printf '%s\n' 'VirtualMachine.State.RemoveSnapshot: permission denied' > "${TMP}/remove.error"
check_failure DR_VMWARE_SNAPSHOT_ACCESS_DENIED
printf '%s\n' 'TaskInProgress' > "${TMP}/remove.error"
check_failure DR_VMWARE_SNAPSHOT_CLEANUP_FAILED
rm -f "${TMP}/remove.error"
[[ -f "${TMP}/snapshot-present" ]]

# The last stable MoRef wins over a legacy stale display name. Own same-run
# children are removed individually, and the parent is removed last.
printf '%s\n' 'ftctl-dr-old-run-cycle-9' > "${TMP}/child-name"
: > "${TMP}/govc.calls"
ftctl_vmware_mover_cleanup_pending_snapshot "${govc_args[@]}"
jq -e '(.cleanupRequired | not) and (.cleanupRetryable | not) and .lifecycleState == "CLEANED"
  and .lastSnapshotRef == "snapshot-42" and .lastSnapshotName == "ftctl-dr-old-run-cycle-8"' \
  "${FTCTL_DR_SOURCE_SNAPSHOT_STATUS_PATH}" >/dev/null
grep '^snapshot.remove' "${TMP}/govc.calls" > "${TMP}/remove.calls"
diff -u <(printf '%s\n' 'snapshot.remove -vm vm-1 -r=false snapshot-43' \
  'snapshot.remove -vm vm-1 -r=false snapshot-42') "${TMP}/remove.calls"

# A freshly read missing object is idempotently complete.
seed_pending
ftctl_vmware_mover_cleanup_pending_snapshot "${govc_args[@]}"
jq -e '(.cleanupRequired | not) and .lifecycleState == "CLEANED"' "${FTCTL_DR_SOURCE_SNAPSHOT_STATUS_PATH}" >/dev/null
! grep -q '^snapshot.remove' "${TMP}/govc.calls"

# Legacy pending state before MoRef resolution uses the unique exact name.
touch "${TMP}/snapshot-present"
seed_pending '' 'ftctl-dr-old-run-cycle-8'
ftctl_vmware_mover_cleanup_pending_snapshot "${govc_args[@]}"
grep -qx 'snapshot.remove -vm vm-1 -r=false snapshot-42' "${TMP}/govc.calls"

check_create_failure() {
  local expected_rc="$1" expected_code="$2" detail="$3" rc=0
  printf '%s\n' "${detail}" > "${TMP}/create.error"
  ftctl_vmware_mover_create_run_snapshot "${govc_args[@]}" 'vm-1' 'ftctl-dr-new-run-cycle-10' || rc=$?
  [[ "${rc}" == "${expected_rc}" ]]
  jq -e --arg code "${expected_code}" '.error_code == $code and (.cleanupRequired | not)' \
    "${FTCTL_DR_SOURCE_SNAPSHOT_STATUS_PATH}" >/dev/null
}
check_create_failure 98 DR_SOURCE_SITE_UNAVAILABLE 'dial tcp: i/o timeout'
check_create_failure 117 DR_VMWARE_SNAPSHOT_ACCESS_DENIED 'Permission to perform this operation was denied'
check_create_failure 118 DR_VMWARE_SNAPSHOT_CREATE_FAILED 'SnapshotFault'

grep -q 'trap '\''ftctl_vmware_mover_on_exit'\'' EXIT' "${ROOT}/lib/ftctl/dr_vmware_mover.sh"
grep -q 'pending_cleanup_sequence=${sequence}' "${ROOT}/lib/ftctl/dr_scheduler.sh"
grep -q 'cycle_state=WAITING_CLEANUP' "${ROOT}/lib/ftctl/dr_scheduler.sh"
grep -q 'sequence=${sequence} reason=${error_code} retryable=true' "${ROOT}/lib/ftctl/dr_scheduler.sh"

echo 'ftctl DR VMware snapshot cleanup smoke: PASS'
