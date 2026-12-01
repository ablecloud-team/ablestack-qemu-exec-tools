#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

PLAN="release-contract-plan"
RUN="release-contract-run"
CONFIG="${TMP}/ftctl.conf"
PLAN_DIR="${TMP}/run/dr-runtime/plans/${PLAN}"

cat > "${CONFIG}" <<EOF
FTCTL_RUN_DIR="${TMP}/run"
FTCTL_DR_TARGET_EXPORT_PERSIST_ROOT="${TMP}/persistent"
FTCTL_LOG_DIR="${TMP}/log"
FTCTL_EVENTS_LOG="${TMP}/log/events.log"
FTCTL_STATE_DIR="${TMP}/run/state"
FTCTL_PROFILE_DIR="${TMP}/profiles"
FTCTL_CLUSTER_CONFIG="${TMP}/cluster.conf"
FTCTL_CLUSTER_DIR="${TMP}/cluster"
FTCTL_CLUSTER_HOSTS_DIR="${TMP}/cluster/hosts"
FTCTL_BLOCKCOPY_TARGET_BASE_DIR="${TMP}/blockcopy"
FTCTL_XML_BACKUP_DIR="${TMP}/xml"
FTCTL_DR_SCHEDULER_INTERVAL_SEC="300"
EOF

mkdir -p "${PLAN_DIR}/runs"
cat > "${PLAN_DIR}/status.state" <<EOF
plan=${PLAN}
run=${RUN}
action=dr-release
state=RELEASED
step=release-completed
progress=100
accepted=true
active_side=TARGET
scheduler_state=STOPPED
scheduler_desired_state=STOPPED
protection_state=UNPROTECTED
profile_removed=true
resource_disposition=RETAIN_OPERATIONAL_VM
released_at=2026-08-21T00:00:00Z
updated_at=2026-08-21T00:00:00Z
EOF
cat > "${PLAN_DIR}/release.json" <<EOF
{"schema_version":1,"contract_version":"dr-release-tombstone-v1","plan_uuid":"${PLAN}","run_uuid":"${RUN}","state":"RELEASED","step":"release-completed","protection_state":"UNPROTECTED","active_side":"TARGET","authority_generation":12,"resource_disposition":"RETAIN_OPERATIONAL_VM","scheduler_state":"STOPPED","worker_state":"IDLE","profile_removed":true,"runtime_removed":false,"vm_mutated":false,"storage_mutated":false,"network_mutated":false,"released_at":"2026-08-21T00:00:00Z"}
EOF

status_json="$(bash "${ROOT}/bin/ablestack_vm_ftctl.sh" dr-status --config "${CONFIG}" --plan "${PLAN}" --json)"
jq -e '.state == "RELEASED" and .step == "release-completed" and .protection_state == "UNPROTECTED" and .resource_disposition == "RETAIN_OPERATIONAL_VM" and .profile_exists == false and .target_rpo_seconds == 300' <<<"${status_json}" >/dev/null

# Rebuild the terminal status from the tombstone after simulated runtime loss.
rm -f "${PLAN_DIR}/status.state"
restored_json="$(bash "${ROOT}/bin/ablestack_vm_ftctl.sh" dr-status --config "${CONFIG}" --plan "${PLAN}" --json)"
jq -e '.state == "RELEASED" and .step == "release-completed" and .protection_state == "UNPROTECTED" and .resource_disposition == "RETAIN_OPERATIONAL_VM" and .scheduler_state == "STOPPED" and .active_side == "TARGET" and .profile_exists == false' <<<"${restored_json}" >/dev/null
[[ -f "${PLAN_DIR}/status.state" ]]
[[ ! -f "${PLAN_DIR}/profile.json" ]]

LIVE_PLAN="tombstone-live-plan"
LIVE_RUN="tombstone-live-release"
LIVE_PATH="${TMP}/run/dr-runtime/plans/${LIVE_PLAN}"
LIVE_RC=0
profile="${TMP}/release-profile.json"
printf '%s\n' '{"source":{"provider":"ABLESTACK"},"target":{"provider":"ABLESTACK"}}' > "${profile}"
released="$(bash "${ROOT}/bin/ablestack_vm_ftctl.sh" dr-release --config "${CONFIG}" \
  --plan "${LIVE_PLAN}" --run "${LIVE_RUN}" --profile-json "${profile}" --wait=true --json)" || LIVE_RC=$?
[[ "${LIVE_RC}" == 0 ]]
jq -e '.state == "RELEASED" and .profile_exists == false' <<< "${released}" >/dev/null
[[ -s "${TMP}/persistent/${LIVE_PLAN}/release.json" ]]
[[ ! -e "${LIVE_PATH}/profile.json" ]]
mv "${LIVE_PATH}" "${TMP}/old-runtime"
reopened="$(bash "${ROOT}/bin/ablestack_vm_ftctl.sh" dr-status --config "${CONFIG}" --plan "${LIVE_PLAN}" --json)"
jq -e '.state == "RELEASED" and .scheduler_state == "STOPPED" and .profile_exists == false' <<< "${reopened}" >/dev/null
reopened_run="$(bash "${ROOT}/bin/ablestack_vm_ftctl.sh" dr-status --config "${CONFIG}" \
  --plan "${LIVE_PLAN}" --run "${LIVE_RUN}" --json)"
jq -e --arg run "${LIVE_RUN}" '.state == "RELEASED" and .result == "ok" and .release_run_uuid == $run' <<< "${reopened_run}" >/dev/null
stale_rc=0
stale="$(bash "${ROOT}/bin/ablestack_vm_ftctl.sh" dr-sync-start --config "${CONFIG}" \
  --plan "${LIVE_PLAN}" --run "stale-run" --profile-json "${profile}" --wait=true --json)" || stale_rc=$?
[[ "${stale_rc}" == 120 && ! -e "${LIVE_PATH}/profile.json" ]]
jq -e '.error_code == "DR_WORKER_LEASE_LOST"' <<< "${stale}" >/dev/null
source "${ROOT}/lib/ftctl/dr_runtime.sh"
current_role=source
role_writes="${TMP}/role-writes"
ftctl_dr_runtime_local_worker_role() { printf '%s\n' "${current_role}"; }
ftctl_dr_runtime_record_worker_role() { printf '%s\n' "$2" >> "${role_writes}"; }
ftctl_dr_runtime_record_export_worker_role test-plan target
current_role=coordinator
ftctl_dr_runtime_record_export_worker_role test-plan target
[[ ! -e "${role_writes}" ]]
current_role=""
ftctl_dr_runtime_record_export_worker_role test-plan target
[[ "$(cat "${role_writes}")" == target ]]
echo "ftctl DR release tombstone smoke: PASS"
