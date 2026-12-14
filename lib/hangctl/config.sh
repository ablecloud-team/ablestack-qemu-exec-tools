#!/usr/bin/env bash
# ---------------------------------------------------------------------
# Copyright 2026 ABLECLOUD
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
# ---------------------------------------------------------------------

# Commit 02 scope:
# - Define defaults
# - Load /etc/ablestack/ablestack-vm-hangctl.conf (or --config)
# - Ensure runtime dirs

HANGCTL_DEFAULT_CONFIG="/etc/ablestack/ablestack-vm-hangctl.conf"

HANGCTL_POLICY_DEFAULT="default"
HANGCTL_DRY_RUN_DEFAULT="0"

HANGCTL_VIRSH_TIMEOUT_SEC_DEFAULT="3"
HANGCTL_QMP_TIMEOUT_SEC_DEFAULT="5"
HANGCTL_QGA_TIMEOUT_SEC_DEFAULT="5"
HANGCTL_CONFIRM_WINDOW_SEC_DEFAULT="120"
HANGCTL_PAUSED_CONFIRM_WINDOW_SEC_DEFAULT="300"
HANGCTL_MIGRATION_CONFIRM_WINDOW_SEC_DEFAULT="3600"
HANGCTL_MIGRATION_PROGRESS_CHECK_SEC_DEFAULT="300"
HANGCTL_VERIFY_TIMEOUT_SEC_DEFAULT="3"
HANGCTL_KILL_GRACE_SEC_DEFAULT="2"

HANGCTL_LOG_MAX_SIZE_MB_DEFAULT="100"
HANGCTL_LOG_ROTATE_COUNT_DEFAULT="5"

HANGCTL_RUN_DIR_DEFAULT="/run/ablestack-vm-hangctl"
HANGCTL_LOG_DIR_DEFAULT="/var/log/ablestack-vm-hangctl"
HANGCTL_EVENTS_LOG_DEFAULT="/var/log/ablestack-vm-hangctl/events.log"
HANGCTL_LOCK_FILE_DEFAULT="/run/ablestack-vm-hangctl/lock"
HANGCTL_STATE_DIR_DEFAULT="/run/ablestack-vm-hangctl/state"

# Commit 09: evidence (pre-action snapshot)
HANGCTL_EVIDENCE_DIR_DEFAULT="/var/log/ablestack-vm-hangctl/evidence"
HANGCTL_EVIDENCE_ENABLE_DEFAULT="1"
HANGCTL_EVIDENCE_DUMPXML_DEFAULT="1"
HANGCTL_EVIDENCE_JOURNAL_SEC_DEFAULT="180"
HANGCTL_EVIDENCE_TIMEOUT_SEC_DEFAULT="3"

# Commit 09: memory dump
HANGCTL_DUMP_ENABLE_DEFAULT="1"
HANGCTL_DUMP_DIR_DEFAULT="/var/lib/libvirt/dump"
HANGCTL_DUMP_TIMEOUT_SEC_DEFAULT="60"
HANGCTL_DUMP_MIN_FREE_GB_DEFAULT="10"
HANGCTL_DUMP_MAX_PER_SCAN_DEFAULT="1"
HANGCTL_DUMP_SHA256_DEFAULT="1"
HANGCTL_DUMP_MODE_DEFAULT="live"

# FTCTL guard: never destroy or crash-dump a VM that is under FTCTL control.
HANGCTL_FTCTL_GUARD_ENABLE_DEFAULT="1"
HANGCTL_FTCTL_RUN_DIR_DEFAULT="/run/ablestack-vm-ftctl"
HANGCTL_FTCTL_STATE_DIR_DEFAULT="/run/ablestack-vm-ftctl/state"
HANGCTL_FTCTL_PROFILE_DIR_DEFAULT="/etc/ablestack/ftctl.d"

# Commit 11: storage guard for multipath-backed block volumes
HANGCTL_STORAGE_GUARD_ENABLE_DEFAULT="1"
HANGCTL_STORAGE_GUARD_TIMEOUT_SEC_DEFAULT="5"
HANGCTL_NFS_GUARD_ENABLE_DEFAULT="1"
HANGCTL_NFS_GUARD_TIMEOUT_SEC_DEFAULT="5"
HANGCTL_NFS_GUARD_PORT_DEFAULT="2049"

# Commit 08.1: optional target filters
HANGCTL_TARGET_VM_DEFAULT=""
HANGCTL_INCLUDE_REGEX_DEFAULT=""

# Commit 10+: libvirtd recovery (HA guarded circuit breaker)
HANGCTL_LIBVIRTD_SERVICE_DEFAULT="libvirtd.service"
HANGCTL_LIBVIRTD_FAIL_THRESHOLD_DEFAULT="5"
HANGCTL_LIBVIRTD_RESTART_ENABLED_DEFAULT="0"
HANGCTL_LIBVIRTD_RESTART_COOLDOWN_SEC_DEFAULT="1800"
HANGCTL_LIBVIRTD_RESTART_TIMEOUT_SEC_DEFAULT="60"
HANGCTL_LIBVIRTD_POST_RESTART_WAIT_SEC_DEFAULT="15"
HANGCTL_LIBVIRTD_HEALTH_TIMEOUT_SEC_DEFAULT="10"
HANGCTL_LIBVIRTD_RESTART_BACKOFF_SEC_DEFAULT="3600"
HANGCTL_LIBVIRTD_RESTART_MAX_PER_HOUR_DEFAULT="1"
HANGCTL_LIBVIRTD_RESTART_ON_API_TIMEOUT_DEFAULT="0"
HANGCTL_LIBVIRTD_EXPECTED_SOCKET_DEFAULT="/var/run/libvirt/libvirt-sock /run/libvirt/libvirt-sock /var/run/libvirt/virtqemud-sock /run/libvirt/virtqemud-sock"

HANGCTL_CLUSTER_GUARD_ENABLE_DEFAULT="1"
HANGCTL_CLUSTER_GUARD_FAIL_CLOSED_DEFAULT="1"
HANGCTL_CLUSTER_GUARD_SETTLE_SEC_DEFAULT="600"
HANGCTL_CLUSTER_GUARD_TIMEOUT_SEC_DEFAULT="5"
HANGCTL_CLUSTER_GUARD_RESOURCE_REGEX_DEFAULT="cloudcenter_res"

hangctl_config_init_defaults() {
  # Effective config variables
  HANGCTL_CONFIG_PATH="${HANGCTL_DEFAULT_CONFIG}"

  HANGCTL_POLICY="${HANGCTL_POLICY_DEFAULT}"
  HANGCTL_DRY_RUN="${HANGCTL_DRY_RUN_DEFAULT}"
  HANGCTL_DRY_RUN_SOURCE=default
  HANGCTL_AUTO_RECOVERY_ENABLED=0
  HANGCTL_POLICY_DIR=/etc/ablestack/hangctl-policies
  HANGCTL_WORKER_DIR=/run/ablestack-vm-hangctl/workers
  HANGCTL_WORKER_MAX_AGE_SEC=30
  HANGCTL_CONFIG_REVISION=''
  HANGCTL_SAMPLE_MAX_AGE_SEC=90
  HANGCTL_RETRY_SEC=1800
  HANGCTL_FOCUS_MAX_WORKERS=4
  HANGCTL_QGA_PROBE_ENABLED=0

  HANGCTL_VIRSH_TIMEOUT_SEC="${HANGCTL_VIRSH_TIMEOUT_SEC_DEFAULT}"
  HANGCTL_QMP_TIMEOUT_SEC="${HANGCTL_QMP_TIMEOUT_SEC_DEFAULT}"
  HANGCTL_QGA_TIMEOUT_SEC="${HANGCTL_QGA_TIMEOUT_SEC_DEFAULT}"
  HANGCTL_CONFIRM_WINDOW_SEC="${HANGCTL_CONFIRM_WINDOW_SEC_DEFAULT}"
  HANGCTL_PAUSED_CONFIRM_WINDOW_SEC="${HANGCTL_PAUSED_CONFIRM_WINDOW_SEC_DEFAULT}"
  HANGCTL_MIGRATION_CONFIRM_WINDOW_SEC="${HANGCTL_MIGRATION_CONFIRM_WINDOW_SEC_DEFAULT}"
  HANGCTL_MIGRATION_PROGRESS_CHECK_SEC="${HANGCTL_MIGRATION_PROGRESS_CHECK_SEC_DEFAULT}"
  HANGCTL_VERIFY_TIMEOUT_SEC="${HANGCTL_VERIFY_TIMEOUT_SEC_DEFAULT}"
  HANGCTL_KILL_GRACE_SEC="${HANGCTL_KILL_GRACE_SEC_DEFAULT}"

  HANGCTL_LOG_MAX_SIZE_MB="${HANGCTL_LOG_MAX_SIZE_MB_DEFAULT}"
  HANGCTL_LOG_ROTATE_COUNT="${HANGCTL_LOG_ROTATE_COUNT_DEFAULT}"  

  HANGCTL_RUN_DIR="${HANGCTL_RUN_DIR_DEFAULT}"
  HANGCTL_LOG_DIR="${HANGCTL_LOG_DIR_DEFAULT}"
  HANGCTL_EVENTS_LOG="${HANGCTL_EVENTS_LOG_DEFAULT}"
  HANGCTL_LOCK_FILE="${HANGCTL_LOCK_FILE_DEFAULT}"
  HANGCTL_STATE_DIR="${HANGCTL_STATE_DIR_DEFAULT}"

  HANGCTL_TARGET_VM="${HANGCTL_TARGET_VM_DEFAULT}"
  HANGCTL_INCLUDE_REGEX="${HANGCTL_INCLUDE_REGEX_DEFAULT}"
  HANGCTL_EXCLUDE_REGEX=""

  # evidence
  HANGCTL_EVIDENCE_DIR="${HANGCTL_EVIDENCE_DIR_DEFAULT}"
  HANGCTL_EVIDENCE_ENABLE="${HANGCTL_EVIDENCE_ENABLE_DEFAULT}"
  HANGCTL_EVIDENCE_DUMPXML="${HANGCTL_EVIDENCE_DUMPXML_DEFAULT}"
  HANGCTL_EVIDENCE_JOURNAL_SEC="${HANGCTL_EVIDENCE_JOURNAL_SEC_DEFAULT}"
  HANGCTL_EVIDENCE_TIMEOUT_SEC="${HANGCTL_EVIDENCE_TIMEOUT_SEC_DEFAULT}"

  # dump
  HANGCTL_DUMP_ENABLE="${HANGCTL_DUMP_ENABLE_DEFAULT}"
  HANGCTL_DUMP_DIR="${HANGCTL_DUMP_DIR_DEFAULT}"
  HANGCTL_DUMP_TIMEOUT_SEC="${HANGCTL_DUMP_TIMEOUT_SEC_DEFAULT}"
  HANGCTL_DUMP_MIN_FREE_GB="${HANGCTL_DUMP_MIN_FREE_GB_DEFAULT}"
  HANGCTL_DUMP_MAX_PER_SCAN="${HANGCTL_DUMP_MAX_PER_SCAN_DEFAULT}"
  HANGCTL_DUMP_SHA256="${HANGCTL_DUMP_SHA256_DEFAULT}"
  HANGCTL_DUMP_MODE="${HANGCTL_DUMP_MODE_DEFAULT}"

  HANGCTL_FTCTL_GUARD_ENABLE="${HANGCTL_FTCTL_GUARD_ENABLE_DEFAULT}"
  HANGCTL_FTCTL_RUN_DIR="${HANGCTL_FTCTL_RUN_DIR_DEFAULT}"
  HANGCTL_FTCTL_STATE_DIR="${HANGCTL_FTCTL_STATE_DIR_DEFAULT}"
  HANGCTL_FTCTL_PROFILE_DIR="${HANGCTL_FTCTL_PROFILE_DIR_DEFAULT}"

  HANGCTL_STORAGE_GUARD_ENABLE="${HANGCTL_STORAGE_GUARD_ENABLE_DEFAULT}"
  HANGCTL_STORAGE_GUARD_TIMEOUT_SEC="${HANGCTL_STORAGE_GUARD_TIMEOUT_SEC_DEFAULT}"
  HANGCTL_NFS_GUARD_ENABLE="${HANGCTL_NFS_GUARD_ENABLE_DEFAULT}"
  HANGCTL_NFS_GUARD_TIMEOUT_SEC="${HANGCTL_NFS_GUARD_TIMEOUT_SEC_DEFAULT}"
  HANGCTL_NFS_GUARD_PORT="${HANGCTL_NFS_GUARD_PORT_DEFAULT}"

  HANGCTL_LIBVIRTD_SERVICE="${HANGCTL_LIBVIRTD_SERVICE_DEFAULT}"
  HANGCTL_LIBVIRTD_FAIL_THRESHOLD="${HANGCTL_LIBVIRTD_FAIL_THRESHOLD_DEFAULT}"
  HANGCTL_LIBVIRTD_RESTART_ENABLED="${HANGCTL_LIBVIRTD_RESTART_ENABLED_DEFAULT}"
  HANGCTL_LIBVIRTD_RESTART_COOLDOWN_SEC="${HANGCTL_LIBVIRTD_RESTART_COOLDOWN_SEC_DEFAULT}"
  HANGCTL_LIBVIRTD_RESTART_TIMEOUT_SEC="${HANGCTL_LIBVIRTD_RESTART_TIMEOUT_SEC_DEFAULT}"
  HANGCTL_LIBVIRTD_POST_RESTART_WAIT_SEC="${HANGCTL_LIBVIRTD_POST_RESTART_WAIT_SEC_DEFAULT}"
  HANGCTL_LIBVIRTD_HEALTH_TIMEOUT_SEC="${HANGCTL_LIBVIRTD_HEALTH_TIMEOUT_SEC_DEFAULT}"
  HANGCTL_LIBVIRTD_RESTART_BACKOFF_SEC="${HANGCTL_LIBVIRTD_RESTART_BACKOFF_SEC_DEFAULT}"
  HANGCTL_LIBVIRTD_RESTART_MAX_PER_HOUR="${HANGCTL_LIBVIRTD_RESTART_MAX_PER_HOUR_DEFAULT}"
  HANGCTL_LIBVIRTD_RESTART_ON_API_TIMEOUT="${HANGCTL_LIBVIRTD_RESTART_ON_API_TIMEOUT_DEFAULT}"
  HANGCTL_LIBVIRTD_EXPECTED_SOCKET="${HANGCTL_LIBVIRTD_EXPECTED_SOCKET_DEFAULT}"

  HANGCTL_CLUSTER_GUARD_ENABLE="${HANGCTL_CLUSTER_GUARD_ENABLE_DEFAULT}"
  HANGCTL_CLUSTER_GUARD_FAIL_CLOSED="${HANGCTL_CLUSTER_GUARD_FAIL_CLOSED_DEFAULT}"
  HANGCTL_CLUSTER_GUARD_SETTLE_SEC="${HANGCTL_CLUSTER_GUARD_SETTLE_SEC_DEFAULT}"
  HANGCTL_CLUSTER_GUARD_TIMEOUT_SEC="${HANGCTL_CLUSTER_GUARD_TIMEOUT_SEC_DEFAULT}"
  HANGCTL_CLUSTER_GUARD_RESOURCE_REGEX="${HANGCTL_CLUSTER_GUARD_RESOURCE_REGEX_DEFAULT}"
}

hangctl_config_apply_cli() {
  # usage: hangctl_config_apply_cli <config_path> <policy> <dry_run>
  local cfg="${1-}"
  local pol="${2-}"
  local dry="${3-}"

  if [[ -n "${cfg}" ]]; then
    HANGCTL_CONFIG_PATH="${cfg}"
  fi
  if [[ -n "${pol}" ]]; then
    HANGCTL_POLICY="${pol}"
  fi
  if [[ "${dry}" == 1 ]]; then
    HANGCTL_DRY_RUN=1
    HANGCTL_DRY_RUN_SOURCE=cli
  fi
}

# A long-running scan must use the exact file that supplied the settings.
# Pin the open inode while sourcing. Rechecks later compare metadata only,
# so replacing the file cannot execute a new shell program inside the scan.
hangctl__config_revision() {
  python3 -I -S -c '
import os
import stat
import sys
s = os.stat(sys.argv[1])
if not stat.S_ISREG(s.st_mode):
    sys.exit(1)
print(s.st_dev, s.st_ino, s.st_ctime_ns, s.st_size, sep=":")
' "$1"
}

hangctl_config_is_current() {
  local path="${HANGCTL_CONFIG_PATH:-}" current
  if [[ "${HANGCTL_CONFIG_REVISION:-}" == missing ]]; then
    [[ ! -e "$path" && ! -L "$path" ]]
    return
  fi
  current="$(hangctl__config_revision "$path" 2>/dev/null)" || return 1
  [[ -n "$current" && "$current" == "${HANGCTL_CONFIG_REVISION:-}" ]]
}

hangctl_config_load_file() {
  local path="${1-}" config_fd revision rc=0
  HANGCTL_CONFIG_REVISION=missing
  if [[ -z "$path" || ( ! -e "$path" && ! -L "$path" ) ]]; then
    return 0
  fi
  [[ -f "$path" ]] || return 2
  exec {config_fd}<"$path" || return 2
  if ! revision="$(hangctl__config_revision "/proc/self/fd/$config_fd")"; then
    exec {config_fd}<&-
    return 2
  fi
  set -a
  # shellcheck disable=SC1090
  source "/proc/self/fd/$config_fd" || rc=$?
  set +a
  exec {config_fd}<&-
  HANGCTL_CONFIG_REVISION=$revision
  if (( rc != 0 )) || [[ "$path" != "$HANGCTL_CONFIG_PATH" ]] || ! hangctl_config_is_current; then
    printf 'ERROR: hangctl configuration changed or failed while loading\n' >&2
    return 2
  fi
}

hangctl_config_load_effective() {
  # usage: hangctl_config_load_effective <config_path> <policy> <dry_run> [command]
  # The config path must be selected before sourcing the file. Older command
  # paths applied --config after loading defaults, which made --config affect
  # log metadata but not behavior.
  local cfg="${1-}"
  local pol="${2-}"
  local dry="${3-}"

  hangctl_config_init_defaults
  if [[ -n "${cfg}" ]]; then
    HANGCTL_CONFIG_PATH="${cfg}"
  fi
  # An omitted setting uses the default. An explicit empty value is invalid.
  unset HANGCTL_DRY_RUN
  hangctl_config_load_file "${HANGCTL_CONFIG_PATH}" || return 2
  if [[ -v HANGCTL_DRY_RUN ]]; then
    HANGCTL_DRY_RUN_SOURCE=config
  else
    HANGCTL_DRY_RUN="${HANGCTL_DRY_RUN_DEFAULT}"
  fi
  if [[ "${HANGCTL_DRY_RUN}" != 0 && "${HANGCTL_DRY_RUN}" != 1 ]]; then
    printf 'ERROR: HANGCTL_DRY_RUN must be 0 or 1 (source=%s, config=%s)\n' \
      "${HANGCTL_DRY_RUN_SOURCE}" "${HANGCTL_CONFIG_PATH}" >&2
    if declare -F hangctl_log_event >/dev/null; then
      hangctl_log_event config config.invalid fail "" "" 2 \
        "reason=invalid_dry_run dry_run_source=${HANGCTL_DRY_RUN_SOURCE} config=${HANGCTL_CONFIG_PATH// /%20}"
    fi
    return 2
  fi
  hangctl_config_apply_cli "" "$pol" "$dry"
  if [[ "${HANGCTL_AUTO_RECOVERY_ENABLED-}" != 0 && "${HANGCTL_AUTO_RECOVERY_ENABLED-}" != 1 ]]; then
    printf 'ERROR: HANGCTL_AUTO_RECOVERY_ENABLED must be 0 or 1\n' >&2
    return 2
  fi
  local number
  for number in "$HANGCTL_WORKER_MAX_AGE_SEC" "$HANGCTL_SAMPLE_MAX_AGE_SEC" "$HANGCTL_RETRY_SEC" "$HANGCTL_CONFIRM_WINDOW_SEC"; do
    if [[ ! "$number" =~ ^[1-9][0-9]{0,4}$ ]] || (( number > 86400 )); then
      printf 'Invalid hangctl observation interval\n' >&2
      return 2
    fi
  done

  # Retain observations across simulated scans without arming real recovery.
  # Keep the live VM-operation locks shared with Cloud in every mode.
  if [[ "${4-}" == check ]]; then
    HANGCTL_STATE_DIR="${HANGCTL_STATE_DIR}/check"
  elif [[ "${HANGCTL_DRY_RUN}" == 1 ]]; then
    HANGCTL_STATE_DIR="${HANGCTL_STATE_DIR}/dry-run"
  fi
}

hangctl_ensure_runtime_dirs() {
  # Ensure runtime/log directories exist
  hangctl_ensure_dir "${HANGCTL_RUN_DIR}" "0755"
  hangctl_ensure_dir "${HANGCTL_LOG_DIR}" "0755"
  hangctl_ensure_dir "${HANGCTL_STATE_DIR}" "0755"

  # Ensure log file parent directory exists
  local log_parent
  log_parent="$(dirname "${HANGCTL_EVENTS_LOG}")"
  hangctl_ensure_dir "${log_parent}" "0755"

  [[ "${HANGCTL_DRY_RUN}" == 1 ]] && return 0

  # Commit 09: evidence dir
  hangctl_ensure_dir "${HANGCTL_EVIDENCE_DIR}" "0755"

  # Commit 09: dump dir (base only; per-incident subdir created later)
  hangctl_ensure_dir "${HANGCTL_DUMP_DIR}" "0755"
}
