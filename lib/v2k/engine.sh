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
#
# (patched) linux_bootstrap cleanup + step extra json safety
# ---------------------------------------------------------------------

set -euo pipefail

V2K_ROOT_DIR="${V2K_ROOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
V2K_LIB_DIR="${V2K_LIB_DIR:-${V2K_ROOT_DIR}/lib/v2k}"
if [[ ! -f "${V2K_LIB_DIR}/logging.sh" ]]; then
  V2K_ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
  V2K_LIB_DIR="${V2K_ROOT_DIR}/lib/ablestack-qemu-exec-tools/v2k"
fi
V2K_NBD_LOCK_ROOT="/var/lock/ablestack-v2k/reservations"

# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/logging.sh"
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/compat.sh"
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/manifest.sh"
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/vmware_govc.sh"
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/transfer_base.sh"
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/transfer_patch.sh"
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/target_libvirt.sh"
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/cloudstack_api.sh"
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/target_cloud.sh"
source "${V2K_LIB_DIR}/controller_policy.sh"
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/guest_configuration.sh"
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/verify.sh"
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/nbd_utils.sh"
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/v2k_target_device.sh"

# [Global Variable for LVM Lock FD]
# We use a global variable to hold the file descriptor for the LVM lock
# so that it persists across function calls until cleanup.
V2K_LVM_LOCK_FD=""

v2k_valid_target_provider() {
  case "${1:-}" in
    libvirt|ablestack-cloud) return 0 ;;
    *) return 1 ;;
  esac
}

v2k_nbd_has_children_types() {
  # Return 0 if dev has suspicious children types (lvm/crypt/raid), meaning "not clean".
  # We intentionally avoid allocating/using such nbd for bootstrap to prevent LVM auto-activation ghosts.
  local dev="$1"
  command -v lsblk >/dev/null 2>&1 || return 1
  # Example output rows: nbd0 disk, nbd0p3 part, rl-root lvm
  # If any child type is lvm/crypt/md/raid, treat as dirty.
  lsblk -rn -o NAME,TYPE "${dev}" 2>/dev/null \
    | awk '
      $2=="lvm" || $2=="crypt" || $2=="raid" || $2=="md" {found=1}
      END{exit(found?0:1)}
    '
}

v2k_nbd_has_any_mountpoints() {
  local dev="$1"
  command -v lsblk >/dev/null 2>&1 || return 1
  lsblk -rn -o MOUNTPOINT "${dev}" 2>/dev/null | grep -q .
}

v2k_nbd_is_connected() {
  # Return 0(true) if /dev/nbdX is currently connected (in-use).
  # Kernel exposes pid when the device is connected.
  local dev="$1"
  local bn sys_pid
  [[ -n "${dev}" ]] || return 1
  bn="${dev##*/}"
  sys_pid="/sys/block/${bn}/pid"
  [[ -r "${sys_pid}" ]] || return 1
  # pid file contains a number when connected; empty/0 when disconnected (depends on kernel)
  local pid
  pid="$(cat "${sys_pid}" 2>/dev/null || true)"
  [[ -n "${pid}" && "${pid}" != "0" ]]
}

v2k_linux_bootstrap_pick_nbd() {
  mkdir -p "${V2K_NBD_LOCK_ROOT}"
  local range="${V2K_LINUX_BOOTSTRAP_NBD_RANGE:-8-15}"
  local start end
  start="${range%-*}"; end="${range#*-}"
  [[ "${start}" =~ ^[0-9]+$ && "${end}" =~ ^[0-9]+$ ]] || { start=8; end=15; }

  local i dev lock_dir pid_file owner_pid

  for ((i=start; i<=end; i++)); do
    dev="/dev/nbd${i}"
    [[ -b "${dev}" ]] || continue
    
    lock_dir="${V2K_NBD_LOCK_ROOT}/nbd${i}.lock.d"
    pid_file="${lock_dir}/pid"

    # 1. Try to reserve the slot first using the same lock discipline as nbd_utils.sh.
    if mkdir "${lock_dir}" 2>/dev/null; then
      echo "$$" > "${pid_file}"
      
      # 2. Check the current device state using the existing helpers.
      if v2k_nbd_is_connected "${dev}" || \
         v2k_nbd_has_any_mountpoints "${dev}" || \
         v2k_nbd_has_children_types "${dev}"; then
         
         rm -rf "${lock_dir}"
         continue
      fi
      
      # Additional guard: verify the kernel pid state as well.
      local kpid
      kpid="$(v2k_nbd_sys_pid "${dev}" 2>/dev/null || true)"
      if [[ -n "${kpid}" && "${kpid}" != "0" ]]; then
         rm -rf "${lock_dir}"
         continue
      fi

      # Success: return only the selected device path for later cleanup handling.
      # The lock directory path is derived later by the cleanup logic.
      echo "${dev}"
      return 0
    else
      # Reservation failed. Check whether the existing lock looks stale.
      if [[ -f "${pid_file}" ]]; then
        owner_pid="$(cat "${pid_file}" 2>/dev/null || true)"
        if [[ -n "${owner_pid}" ]] && ! kill -0 "${owner_pid}" 2>/dev/null; then
           # If the owner is gone and the device is now free, remove the stale lock.
           if ! v2k_nbd_is_connected "${dev}"; then
             rm -rf "${lock_dir}"
           fi
        fi
      fi
    fi
  done
  return 1
}
 
v2k_mountpoint_is_mounted() {
  # Return 0(true) if path is a mountpoint (robust).
  local p="${1:-}"
  [[ -n "${p}" ]] || return 1
  command -v findmnt >/dev/null 2>&1 || { mountpoint -q "${p}" 2>/dev/null; return $?; }
  findmnt -rn "${p}" >/dev/null 2>&1
}

v2k_linux_bootstrap_umount_robust() {
  # Robust unmount with retries and fallbacks.
  #
  # Usage:
  #   v2k_linux_bootstrap_umount_robust <path> [--recursive]
  #
  # Policy:
  # - try umount
  # - if fails and --recursive => umount -R
  # - retry a few times (udev settle + sleep)
  # - last resort: umount -l (lazy)
  #
  # Never hard-fail caller; return rc for observability.
  local p="${1:-}"
  local recursive=0
  shift || true
  if [[ "${1:-}" == "--recursive" ]]; then
    recursive=1
  fi
  [[ -n "${p}" ]] || return 0

  # fast-path: not mounted
  if ! v2k_mountpoint_is_mounted "${p}"; then
    return 0
  fi

  local out rc
  local i
  for i in 1 2 3; do
    if [[ "${recursive}" -eq 1 ]]; then
      v2k_linux_bootstrap_run_event "cmd_umount_r_try" out rc -- umount -R "${p}"
    else
      v2k_linux_bootstrap_run_event "cmd_umount_try" out rc -- umount "${p}"
    fi
    if [[ "${rc}" -eq 0 ]]; then
      v2k_event INFO "linux_bootstrap" "" "umount_ok" \
        "$(v2k_linux_bootstrap_json --arg path "${p}" --argjson recursive "${recursive}" --argjson attempt "${i}" '{path:$path,recursive:$recursive,attempt:$attempt}')"
      return 0
    fi
    udevadm settle >/dev/null 2>&1 || true
    sleep 0.2
    # if already unmounted between retries
    if ! v2k_mountpoint_is_mounted "${p}"; then
      return 0
    fi
  done

  # last resort: lazy umount (best-effort)
  if [[ "${recursive}" -eq 1 ]]; then
    v2k_linux_bootstrap_run_event "cmd_umount_r_lazy" out rc -- umount -R -l "${p}"
  else
    v2k_linux_bootstrap_run_event "cmd_umount_lazy" out rc -- umount -l "${p}"
  fi
  v2k_event WARN "linux_bootstrap" "" "umount_lazy_attempted" \
    "$(v2k_linux_bootstrap_json --arg path "${p}" --argjson recursive "${recursive}" --argjson rc "${rc}" '{path:$path,recursive:$recursive,rc:$rc}')"
  return "${rc}"
}

v2k_linux_bootstrap_mount_robust() {
  # Robust mount wrapper with observability and idempotency.
  #
  # Usage:
  #   v2k_linux_bootstrap_mount_robust <src> <dst> <opts>
  # Example:
  #   v2k_linux_bootstrap_mount_robust "${dev}" "${mnt}" "ro"
  #
  # Returns mount rc (caller may decide).
  local src="${1:-}" dst="${2:-}" opts="${3:-}"
  [[ -n "${src}" && -n "${dst}" ]] || return 2
  mkdir -p "${dst}" >/dev/null 2>&1 || true

  # already mounted -> verify SOURCE matches expected src; otherwise remount
  if v2k_mountpoint_is_mounted "${dst}"; then
    local cur_src
    cur_src="$(findmnt -rn -o SOURCE --target "${dst}" 2>/dev/null || true)"
    if [[ -n "${cur_src}" && "${cur_src}" == "${src}" ]]; then
      v2k_event INFO "linux_bootstrap" "" "mount_skip_already_mounted" \
        "$(v2k_linux_bootstrap_json --arg src "${src}" --arg dst "${dst}" --arg opts "${opts}" --arg cur_src "${cur_src}" '{src:$src,dst:$dst,opts:$opts,cur_src:$cur_src}')"
      return 0
    fi
    v2k_event WARN "linux_bootstrap" "" "mount_dst_busy_remount" \
      "$(v2k_linux_bootstrap_json --arg src "${src}" --arg dst "${dst}" --arg cur_src "${cur_src}" '{src:$src,dst:$dst,cur_src:$cur_src}')"
    v2k_linux_bootstrap_umount_robust "${dst}" --recursive >/dev/null 2>&1 || true
  fi

  local out rc
  if [[ -n "${opts}" ]]; then
    v2k_linux_bootstrap_run_event "cmd_mount" out rc -- mount -o "${opts}" "${src}" "${dst}"
  else
    v2k_linux_bootstrap_run_event "cmd_mount" out rc -- mount "${src}" "${dst}"
  fi
  return "${rc}"
}

v2k_linux_bootstrap_mount_typed_robust() {
  # Mount a pseudo-filesystem with an explicit type. Paths such as /proc and
  # /sys are not block devices and must never be passed to plain
  # "mount <source> <target>".
  #
  # Usage:
  #   v2k_linux_bootstrap_mount_typed_robust <type> <source> <target> [opts]
  local fs_type="${1:-}" src="${2:-}" dst="${3:-}" opts="${4:-}"
  [[ -n "${fs_type}" && -n "${src}" && -n "${dst}" ]] || return 2
  [[ "${fs_type}" =~ ^[[:alnum:]_.-]+$ ]] || return 2
  mkdir -p "${dst}" >/dev/null 2>&1 || true

  if v2k_mountpoint_is_mounted "${dst}"; then
    local current_type
    current_type="$(findmnt -rn -o FSTYPE --target "${dst}" 2>/dev/null || true)"
    if [[ "${current_type}" == "${fs_type}" ]]; then
      v2k_event INFO "linux_bootstrap" "" "mount_typed_skip_already_mounted" \
        "$(v2k_linux_bootstrap_json \
          --arg type "${fs_type}" \
          --arg src "${src}" \
          --arg dst "${dst}" \
          '{type:$type,src:$src,dst:$dst}')"
      return 0
    fi
    v2k_linux_bootstrap_umount_robust "${dst}" --recursive >/dev/null 2>&1 || true
  fi

  local -a mount_cmd=(mount -t "${fs_type}")
  if [[ -n "${opts}" ]]; then
    mount_cmd+=(-o "${opts}")
  fi
  mount_cmd+=("${src}" "${dst}")

  local mount_out="" mount_rc=0
  v2k_linux_bootstrap_run_event "cmd_mount_${fs_type}" mount_out mount_rc -- \
    "${mount_cmd[@]}"
  if [[ "${mount_rc}" -ne 0 ]]; then
    v2k_event ERROR "linux_bootstrap" "" "mount_typed_failed" \
      "$(v2k_linux_bootstrap_json \
        --arg type "${fs_type}" \
        --arg src "${src}" \
        --arg dst "${dst}" \
        --argjson rc "${mount_rc}" \
        --arg out "$(printf '%s' "${mount_out}" | head -c 1500)" \
        '{type:$type,src:$src,dst:$dst,rc:$rc,out:$out}')"
  fi
  return "${mount_rc}"
}

v2k_is_linux_guest() {
  # Return 0(true) if the guest looks like Linux.
  #
  # NOTE:
  # guestFamily may be empty in some environments even for Linux guests.
  # Example: guestId may indicate Linux while guestFamily is blank.
  #
  # Policy:
  # 1) If guestFamily is linuxGuest, treat the guest as Linux.
  # 2) Otherwise infer Linux from guestId, guestFullName, or osFullName.
  local gf gid gfull osfull probe
  gf="$(jq -r '.source.vm.guestFamily // empty' "${V2K_MANIFEST}" 2>/dev/null || true)"
  if [[ "${gf}" == "linuxGuest" ]]; then
    return 0
  fi

  gid="$(jq -r '.source.vm.guestId // .source.vm.guest_id // empty' "${V2K_MANIFEST}" 2>/dev/null || true)"
  gfull="$(jq -r '.source.vm.guestFullName // .source.vm.guest_full_name // empty' "${V2K_MANIFEST}" 2>/dev/null || true)"
  osfull="$(jq -r '.source.vm.osFullName // .source.vm.os_full_name // empty' "${V2K_MANIFEST}" 2>/dev/null || true)"

  probe="$(printf '%s %s %s' "${gid}" "${gfull}" "${osfull}" | tr '[:upper:]' '[:lower:]')"
  [[ "${probe}" =~ (linux|rocky|rockylinux|rhel|redhat|centos|alma|ubuntu|debian|suse|opensuse|fedora|oraclelinux) ]]
}

v2k_is_safe_mode() {
  [[ "${V2K_SAFE_MODE:-0}" -eq 1 ]]
}

v2k_should_skip_incr_phase() {
  # Policy:
  # - safe-mode => skip incr regardless of OS
  # - (Modified) Linux guest also performs incr sync (same as Windows)
  if v2k_is_safe_mode; then
    return 0
  fi
  if v2k_is_linux_guest; then
    return 1
  fi
  return 1
}

v2k_require_linux_bootstrap_deps() {
  command -v qemu-nbd >/dev/null 2>&1 || return 1
  command -v lsblk >/dev/null 2>&1 || return 1
  command -v mount >/dev/null 2>&1 || return 1
  command -v umount >/dev/null 2>&1 || return 1
  command -v chroot >/dev/null 2>&1 || return 1
  return 0
}

v2k_has_lvm_tools() {
  command -v lvm >/dev/null 2>&1 || return 1
  command -v vgscan >/dev/null 2>&1 || return 1
  command -v vgchange >/dev/null 2>&1 || return 1
  command -v lvs >/dev/null 2>&1 || return 1
  return 0
}

v2k_linux_guest_has_identity_markers() {
  local rootmnt="${1:-}"
  [[ -n "${rootmnt}" && -d "${rootmnt}" ]] || return 1

  local markers=(
    "${rootmnt}/etc/os-release"
    "${rootmnt}/usr/lib/os-release"
    "${rootmnt}/etc/redhat-release"
    "${rootmnt}/etc/system-release"
    "${rootmnt}/etc/centos-release"
    "${rootmnt}/etc/rocky-release"
    "${rootmnt}/etc/almalinux-release"
    "${rootmnt}/etc/oracle-release"
    "${rootmnt}/etc/fedora-release"
    "${rootmnt}/etc/SuSE-release"
    "${rootmnt}/etc/lsb-release"
    "${rootmnt}/etc/debian_version"
  )

  local f
  for f in "${markers[@]}"; do
    [[ -f "${f}" ]] && return 0
  done
  return 1
}

v2k_linux_guest_detect_distro() {
  local rootmnt="${1:-}"
  [[ -n "${rootmnt}" && -d "${rootmnt}" ]] || return 1

  ROOTMNT="${rootmnt}" python3 - <<'PY'
import json
import os
from pathlib import Path

root = Path(os.environ["ROOTMNT"])
result = {"id": "", "like": "", "version_id": "", "pretty_name": "", "source": ""}

def parse_shell_kv(path: Path):
    data = {}
    for raw in path.read_text(encoding="utf-8", errors="ignore").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        data[key] = value.strip().strip('"').strip("'")
    return data

for candidate in (root / "etc/os-release", root / "usr/lib/os-release"):
    if candidate.is_file():
        data = parse_shell_kv(candidate)
        result["id"] = data.get("ID", "")
        result["like"] = data.get("ID_LIKE", "")
        result["version_id"] = data.get("VERSION_ID", "")
        result["pretty_name"] = data.get("PRETTY_NAME", "")
        result["source"] = str(candidate.relative_to(root))
        print(json.dumps(result))
        raise SystemExit(0)

release_candidates = [
    ("redhat", "rhel fedora", root / "etc/redhat-release"),
    ("rhel", "rhel fedora", root / "etc/system-release"),
    ("centos", "rhel fedora", root / "etc/centos-release"),
    ("rocky", "rhel fedora", root / "etc/rocky-release"),
    ("almalinux", "rhel fedora", root / "etc/almalinux-release"),
    ("oracle", "rhel fedora", root / "etc/oracle-release"),
    ("fedora", "rhel fedora", root / "etc/fedora-release"),
    ("suse", "suse", root / "etc/SuSE-release"),
]
for distro_id, like, candidate in release_candidates:
    if candidate.is_file():
        result["id"] = distro_id
        result["like"] = like
        result["pretty_name"] = candidate.read_text(encoding="utf-8", errors="ignore").strip()
        result["source"] = str(candidate.relative_to(root))
        print(json.dumps(result))
        raise SystemExit(0)

if (root / "etc/debian_version").is_file():
    result["id"] = "debian"
    result["like"] = "debian"
    result["pretty_name"] = (root / "etc/debian_version").read_text(encoding="utf-8", errors="ignore").strip()
    result["source"] = "etc/debian_version"
    print(json.dumps(result))
    raise SystemExit(0)

if (root / "etc/lsb-release").is_file():
    data = parse_shell_kv(root / "etc/lsb-release")
    result["id"] = data.get("DISTRIB_ID", "").lower()
    result["version_id"] = data.get("DISTRIB_RELEASE", "")
    result["pretty_name"] = data.get("DISTRIB_DESCRIPTION", "")
    result["source"] = "etc/lsb-release"
    print(json.dumps(result))
    raise SystemExit(0)

print(json.dumps(result))
PY
}

v2k_linux_guest_detect_bootloader() {
  local rootmnt="${1:-}"
  [[ -n "${rootmnt}" && -d "${rootmnt}" ]] || return 1

  local bootloader="unknown" source=""
  if [[ -d "${rootmnt}/boot/grub2" || -f "${rootmnt}/boot/grub2/grub.cfg" ]]; then
    bootloader="grub2"
    source="boot/grub2"
  elif [[ -d "${rootmnt}/boot/grub" || -f "${rootmnt}/boot/grub/grub.cfg" ]]; then
    bootloader="grub"
    source="boot/grub"
  elif [[ -d "${rootmnt}/boot/efi/EFI" ]]; then
    bootloader="uefi"
    source="boot/efi/EFI"
  elif [[ -f "${rootmnt}/etc/default/grub" ]]; then
    bootloader="grub-default"
    source="etc/default/grub"
  fi

  jq -nc --arg bootloader "${bootloader}" --arg source "${source}" \
    '{bootloader:$bootloader,source:$source}'
}

v2k_linux_bootstrap_try_mount_partitions() {
  # Try to find the guest root by mounting partitions directly and checking
  # common distro identity markers such as os-release or *release files.
  local nbd_dev="$1" mnt="$2"
  local part root_part=""
  for part in "${nbd_dev}"p[0-9]*; do
    [[ -b "${part}" ]] || continue
    # guard: clear any leftover mount on mnt (prevents false rc=0 from mount_robust)
    v2k_linux_bootstrap_umount_robust "${mnt}" --recursive >/dev/null 2>&1 || true
    # Skip LVM PV partitions early; they usually do not contain guest identity files.
    if lsblk -rn -o FSTYPE "${part}" 2>/dev/null | grep -qx "LVM2_member"; then
      continue
    fi
    # Observability: log each mount attempt and its result.
    local mout mrc
    v2k_linux_bootstrap_wait_blockdev "${part}" 5 || true
    v2k_linux_bootstrap_run_event "mount_try_partition" mout mrc -- \
      v2k_linux_bootstrap_mount_robust "${part}" "${mnt}" "ro"

    if [[ "${mrc}" -ne 0 ]]; then
      v2k_event INFO "linux_bootstrap" "" "mount_try_partition_failed" \
        "$(v2k_linux_bootstrap_json \
          --arg part "${part}" \
          --argjson rc "${mrc}" \
          --arg note "mount failed" \
          '{part:$part,rc:$rc,note:$note}')"
      continue
    fi

    local has_identity=0
    if v2k_linux_guest_has_identity_markers "${mnt}"; then
      has_identity=1
    fi
    v2k_event INFO "linux_bootstrap" "" "mount_try_partition_probe" \
      "$(v2k_linux_bootstrap_json \
        --arg part "${part}" \
        --argjson has_identity "${has_identity}" \
        '{part:$part,has_identity:$has_identity}')"

    if [[ "${has_identity}" -eq 1 ]]; then
      root_part="${part}"
      v2k_linux_bootstrap_umount_robust "${mnt}" >/dev/null 2>&1 || true
      echo "${root_part}"
      return 0
    fi
    v2k_linux_bootstrap_umount_robust "${mnt}" >/dev/null 2>&1 || true
  done
  return 1
}

v2k_linux_bootstrap_dbg_cmd() {
  # Run a command and return compact single-line output for event logging.
  # Never fail the caller.
  local out
  out="$(
    v2k_linux_bootstrap_close_child_lock_fds
    "$@" 2>&1
  )"
  out="$(printf '%s' "${out}" | tr '\n' ' ' | sed -E 's/[[:space:]]+/ /g' | head -c 2000 || true)"
  printf '%s' "${out}"
}

v2k_linux_bootstrap_close_child_lock_fds() {
  # Called only from command-substitution subshells. Keep serialization locks
  # open in the parent shell, but do not leak them into lvm/qemu child tools.
  local fd
  for fd in "${V2K_BOOTSTRAP_LOCK_FD:-}" "${V2K_LVM_LOCK_FD:-}"; do
    [[ "${fd}" =~ ^[0-9]+$ ]] || continue
    eval "exec ${fd}>&-" 2>/dev/null || true
  done
}

v2k_linux_bootstrap_run_capture() {
  # Run command safely under set -e, capturing stdout/stderr + rc.
  # IMPORTANT: Do NOT call this via command substitution $(...) if you need rc/out vars.
  #
  # Usage:
  #   local out rc
  #   v2k_linux_bootstrap_run_capture out rc -- <cmd> <args...>
  #   echo "$rc" ; echo "$out"
  local __out_var="$1"; shift
  local __rc_var="$1"; shift
  [[ "$1" == "--" ]] && shift

  # Keep internal names distinct from caller-provided variable names. Bash
  # uses dynamic scoping for local variables, so reusing "_out"/"_rc" here
  # would shadow callers that request results with those common names.
  local captured_output="" captured_rc=0
  local _errexit=0
  shopt -qo errexit && _errexit=1
  set +e
  if [[ $# -gt 0 ]]; then
    captured_output="$(
      v2k_linux_bootstrap_close_child_lock_fds
      "$@" 2>&1
    )"
    captured_rc=$?
  else
    captured_output="(no command)"
    captured_rc=127
  fi
  (( _errexit )) && set -e || set +e

  # single-line compact for event log
  captured_output="$(printf '%s' "${captured_output}" | tr '\n' ' ' | sed -E 's/[[:space:]]+/ /g')"

  printf -v "${__out_var}" '%s' "${captured_output}"
  printf -v "${__rc_var}"  '%s' "${captured_rc}"
}

v2k_linux_bootstrap_cmd_str() {
  # Build a readable shell-ish command string for logging.
  # NOTE: This is for observability only (not for re-execution).
  local s="" a
  for a in "$@"; do
    if [[ -z "${s}" ]]; then
      s="${a}"
      continue
    fi
    # naive quoting: quote if contains whitespace or quotes
    if [[ "${a}" =~ [[:space:]\"] ]]; then
      a="${a//\\/\\\\}"
      a="${a//\"/\\\"}"
      s+=" \"${a}\""
    else
      s+=" ${a}"
    fi
  done
  printf '%s' "${s}"
}

v2k_linux_bootstrap_run_event() {
  # Run a command with rc/out capture and emit an event with the exact cmdline.
  # Usage:
  #   local out rc
  #   v2k_linux_bootstrap_run_event "event_name" out rc -- <cmd> <args...>
  local ev="$1"; shift
  local __out_var="$1"; shift
  local __rc_var="$1"; shift
  [[ "$1" == "--" ]] && shift
  local cmdline
  cmdline="$(v2k_linux_bootstrap_cmd_str "$@")"

  # Keep these names distinct from both the caller and run_capture internals.
  local event_output="" event_rc=0
  v2k_linux_bootstrap_run_capture event_output event_rc -- "$@"
  printf -v "${__out_var}" '%s' "${event_output}"
  printf -v "${__rc_var}"  '%s' "${event_rc}"

  # Truncate output for event payload safety
  local out_short=""
  out_short="$(printf '%s' "${event_output}" | head -c 1500)"

  v2k_event INFO "linux_bootstrap" "" "${ev}" \
    "$(v2k_linux_bootstrap_json \
      --arg cmd "${cmdline}" \
      --argjson rc "${event_rc}" \
      --arg out "${out_short}" \
      '{cmd:$cmd,rc:$rc,out:$out}')"
}

v2k_linux_bootstrap_wait_blockdev() {
  # Wait briefly for a block device node to become ready (race guard).
  # Returns 0 if device is a block node within timeout, non-zero otherwise.
  local dev="$1"
  local timeout_sec="${2:-5}"
  local start_ts now_ts
  start_ts="$(date +%s 2>/dev/null || echo 0)"
  while true; do
    [[ -b "${dev}" ]] && return 0
    udevadm settle >/dev/null 2>&1 || true
    now_ts="$(date +%s 2>/dev/null || echo 0)"
    if [[ $((now_ts - start_ts)) -ge "${timeout_sec}" ]]; then
      return 1
    fi
    sleep 0.2
  done
}

v2k_linux_bootstrap_nbd_size_bytes() {
  local dev="$1"
  local size_bytes
  size_bytes="$(blockdev --getsize64 "${dev}" 2>/dev/null || echo 0)"
  if [[ "${size_bytes}" =~ ^[0-9]+$ ]]; then
    printf '%s' "${size_bytes}"
  else
    printf '0'
  fi
}

v2k_linux_bootstrap_connect_nbd() {
  local img="$1"
  local format="$2"
  local nbd_dev="$3"

  case "${format}" in
    raw|qcow2) ;;
    *)
      v2k_event ERROR "linux_bootstrap" "" "qemu_nbd_format_invalid" \
        "$(v2k_linux_bootstrap_json \
          --arg nbd "${nbd_dev}" \
          --arg img "${img}" \
          --arg format "${format}" \
          '{nbd:$nbd,img:$img,format:$format}')"
      return 79
      ;;
  esac

  local qout="" qrc=0
  v2k_linux_bootstrap_run_event "cmd_qemu_nbd_connect" qout qrc -- \
    qemu-nbd --connect="${nbd_dev}" --format="${format}" --cache=none "${img}"

  if [[ "${qrc}" -ne 0 ]]; then
    local failed_size
    failed_size="$(v2k_linux_bootstrap_nbd_size_bytes "${nbd_dev}")"
    v2k_event ERROR "linux_bootstrap" "" "qemu_nbd_connect_failed" \
      "$(v2k_linux_bootstrap_json \
        --arg nbd "${nbd_dev}" \
        --arg img "${img}" \
        --arg format "${format}" \
        --arg out "$(printf '%s' "${qout}" | head -c 1500)" \
        --argjson rc "${qrc}" \
        --argjson size_bytes "${failed_size}" \
        '{nbd:$nbd,img:$img,format:$format,rc:$rc,size_bytes:$size_bytes,out:$out}')"
    return 79
  fi

  local attempt=0 max_attempts=30 size_bytes=0
  while [[ "${attempt}" -lt "${max_attempts}" ]]; do
    size_bytes="$(v2k_linux_bootstrap_nbd_size_bytes "${nbd_dev}")"
    if [[ "${size_bytes}" -gt 0 ]]; then
      v2k_event INFO "linux_bootstrap" "" "qemu_nbd_connect_ready" \
        "$(v2k_linux_bootstrap_json \
          --arg nbd "${nbd_dev}" \
          --arg img "${img}" \
          --arg format "${format}" \
          --argjson size_bytes "${size_bytes}" \
          '{nbd:$nbd,img:$img,format:$format,size_bytes:$size_bytes}')"
      return 0
    fi
    attempt=$((attempt + 1))
    udevadm settle >/dev/null 2>&1 || true
    sleep 0.2
  done

  v2k_event ERROR "linux_bootstrap" "" "qemu_nbd_connect_not_ready" \
    "$(v2k_linux_bootstrap_json \
      --arg nbd "${nbd_dev}" \
      --arg img "${img}" \
      --arg format "${format}" \
      --argjson attempts "${max_attempts}" \
      '{nbd:$nbd,img:$img,format:$format,attempts:$attempts}')"
  return 79
}

v2k_linux_bootstrap_json() {
  # Build valid JSON safely.
  # Example: v2k_linux_bootstrap_json --arg k v --argjson n 1 '{k:$k,n:$n}'
  jq -nc "$@"
}

v2k_linux_bootstrap_lvm_pv_candidates() {
  # Echo PV partition paths on this nbd device (e.g. /dev/nbd8p3)
  local nbd_dev="$1"
  local bn
  [[ -n "${nbd_dev}" ]] || return 1
  bn="${nbd_dev##*/}"
  # Prefer partitions only; raw disk PV is uncommon but keep as fallback.
  # Only partitions that are LVM PVs (FSTYPE=LVM2_member)
  lsblk -rn -o NAME,FSTYPE "/dev/${bn}" 2>/dev/null \
    | awk '$2=="LVM2_member"{print "/dev/"$1}'
}

v2k_linux_bootstrap_lvm_vg_names_from_report() {
  # Parse only structured LVM JSON. If stderr or any other diagnostic text
  # contaminates the payload, fail closed instead of treating its first word
  # (for example "File") as a volume-group name.
  jq -er '
    [.report[]?.vg[]?.vg_name // empty]
    | map(gsub("^\\s+|\\s+$"; ""))
    | map(select(length > 0))
    | unique[]
  ' 2>/dev/null
}

v2k_linux_bootstrap_lvm_try_activate_by_pv() {
  # Deterministic activation: activate only VGs that live on the given PV.
  # This is much more stable than scanning everything when duplicate PVID warnings exist.
  local nbd_dev="$1" pv="$2"
  v2k_has_lvm_tools || return 1
  [[ -b "${pv}" ]] || return 1

  local bn cfg
  bn="${nbd_dev##*/}"
  cfg="devices { filter=[ \"a|^/dev/${bn}p[0-9]+$|\", \"a|^/dev/${bn}$|\", \"r|.*|\" ] }"

  udevadm settle >/dev/null 2>&1 || true

  # Activate only this PV's VG(s)
  local act_out act_rc
  # NOTE: avoid "|| true" because it destroys rc observability.
  # Also keep options after command for compatibility with some lvm wrappers.
  v2k_linux_bootstrap_run_event "cmd_pvscan_activate" act_out act_rc -- \
    lvm pvscan --config "${cfg}" --cache --activate ay "${pv}"

  v2k_event INFO "linux_bootstrap" "" "lvm_pvscan_activate" \
    "$(v2k_linux_bootstrap_json \
      --arg pv "${pv}" \
      --argjson rc "${act_rc}" \
      --arg out "$(printf '%s' "${act_out}" | head -c 1500)" \
      '{pv:$pv,rc:$rc,out:$out}')"

  udevadm settle >/dev/null 2>&1 || true

  # If pvscan returned rc==0, treat the activation preparation step as successful.
  # Actual LV activation is still verified later after vgchange -ay.
  [[ "${act_rc}" -eq 0 ]] && return 0
  return 2
}

v2k_linux_bootstrap_lvm_try_activate_vg_name() {
  # Fallback: if VG name can be discovered, activate that VG explicitly.
  local nbd_dev="$1" vg="$2"
  v2k_has_lvm_tools || return 1
  [[ -n "${vg}" ]] || return 1

  local bn cfg
  bn="${nbd_dev##*/}"
  cfg="devices { filter=[ \"a|^/dev/${bn}p[0-9]+$|\", \"a|^/dev/${bn}$|\", \"r|.*|\" ] }"

  local out rc
  v2k_linux_bootstrap_run_event "cmd_vgchange_activate" out rc -- \
    lvm vgchange --config "${cfg}" -ay "${vg}"
  v2k_event INFO "linux_bootstrap" "" "lvm_vgchange_activate" \
    "$(v2k_linux_bootstrap_json \
      --arg vg "${vg}" \
      --argjson rc "${rc}" \
      --arg out "$(printf '%s' "${out}" | head -c 1500)" \
      '{vg:$vg,rc:$rc,out:$out}')"
  udevadm settle >/dev/null 2>&1 || true

  if lvm lvs --config "${cfg}" --noheadings -o lv_attr "${vg}" 2>/dev/null \
      | awk '{$1=$1}; $1 ~ /a/ {found=1} END{exit(found?0:1)}'; then
    return 0
  fi
  return 2
}

v2k_linux_bootstrap_lvm_find_vgs_on_nbd() {
  # Echo VG names discovered on nbd partitions (deduped).
  # We intentionally scope all LVM operations to the given nbd device via --config filter.
  local nbd_dev="$1"
  v2k_has_lvm_tools || return 1

  local bn cfg
  [[ -n "${nbd_dev}" ]] || return 1
  bn="${nbd_dev##*/}"
  cfg="devices { filter=[ \"a|^/dev/${bn}p[0-9]+$|\", \"a|^/dev/${bn}$|\", \"r|.*|\" ] }"

  # PV -> VG mapping from this device only
  # pvs output example: /dev/nbd8p3 rl
  lvm pvs --config "${cfg}" --noheadings -o vg_name 2>/dev/null \
    | awk '{$1=$1}; $1!="" {print $1}' \
    | sort -u
}

v2k_linux_bootstrap_lvm_activate_vg() {
  local nbd_dev="$1" vg="$2"
  v2k_has_lvm_tools || return 1
  [[ -n "${vg}" ]] || return 1

  local bn cfg
  bn="${nbd_dev##*/}"
  cfg="devices { filter=[ \"a|^/dev/${bn}p[0-9]+$|\", \"a|^/dev/${bn}$|\", \"r|.*|\" ] }"

  # [CRITICAL ADDITION] VG Name Collision Locking
  # If multiple VMs have the same VG name (e.g. "rl"), we MUST serialize activation.
  # Otherwise, kernel device mapper will reject duplicate /dev/mapper/rl-root names.
  local lock_file="/var/lock/ablestack-v2k/lvm_name_${vg}.lock"
  mkdir -p "$(dirname "${lock_file}")"
  
  # Open lock file on a new file descriptor
  local lock_fd
  eval "exec {lock_fd}>${lock_file}"
  
  v2k_event INFO "linux_bootstrap" "" "lvm_lock_acquire_wait" "{\"vg\":\"${vg}\"}"
  
  # Wait for exclusive lock (timeout 300s to prevent indefinite hang)
  if ! flock -x -w 300 "${lock_fd}"; then
      v2k_event ERROR "linux_bootstrap" "" "lvm_lock_timeout" "{\"vg\":\"${vg}\"}"
      eval "exec ${lock_fd}>&-"
      return 5
  fi
  
  # Lock acquired! Store FD globally so cleanup() can release it later.
  # We DO NOT close it here; holding it keeps the VG exclusively ours.
  V2K_LVM_LOCK_FD="${lock_fd}"
  v2k_event INFO "linux_bootstrap" "" "lvm_lock_acquired" "{\"vg\":\"${vg}\"}"

  # [CRITICAL ADDITION] VG Name Collision Locking
  # If multiple VMs have the same VG name (e.g. "rl"), we MUST serialize activation.
  # Otherwise, kernel device mapper will reject duplicate /dev/mapper/rl-root names.
  local lock_file="/var/lock/ablestack-v2k/lvm_name_${vg}.lock"
  mkdir -p "$(dirname "${lock_file}")"
  local lock_fd
  eval "exec {lock_fd}>${lock_file}"
  
  v2k_event INFO "linux_bootstrap" "" "lvm_lock_acquire_wait" "{\"vg\":\"${vg}\"}"
  if ! flock -x -w 300 "${lock_fd}"; then
      v2k_event ERROR "linux_bootstrap" "" "lvm_lock_timeout" "{\"vg\":\"${vg}\"}"
      eval "exec ${lock_fd}>&-"
      return 5
  fi
  # Lock acquired! Store FD globally so cleanup() can release it later.
  V2K_LVM_LOCK_FD="${lock_fd}"
  v2k_event INFO "linux_bootstrap" "" "lvm_lock_acquired" "{\"vg\":\"${vg}\"}"

  udevadm settle >/dev/null 2>&1 || true

  # Activate
  if ! lvm vgchange --config "${cfg}" -ay "${vg}" >/dev/null 2>&1; then
    # If activation fails, we should release lock immediately to be polite,
    # though cleanup() will catch it too.
    return 2
  fi

  udevadm settle >/dev/null 2>&1 || true
  if lvm lvs --config "${cfg}" --noheadings -o lv_attr "${vg}" 2>/dev/null \
      | awk '{$1=$1}; $1 ~ /a/ {found=1} END{exit(found?0:1)}'; then
    return 0
  fi
  return 3
}

# LVM filters constrain discovery, not the global /dev/VG/LV symlinks.
# Require every underlying disk to be this job's NBD before even a read-only
# mount: XFS may write during journal recovery.
v2k_linux_bootstrap_owned_device() {
  local device="$1" nbd="$2" ancestry
  [[ "$nbd" =~ ^/dev/nbd[0-9]+$ ]] || return 1
  ancestry="$(lsblk -s -r -n -p -o NAME,TYPE -- "$device")" || return 1
  awk -v expected="$nbd" '
    NF != 2 { exit 1 }
    $2 == "disk" { if ($1 != expected) exit 1; matched = 1 }
    $2 != "disk" && $2 != "part" && $2 != "lvm" { exit 1 }
    END { if (!matched) exit 1 }
  ' <<< "$ancestry"
}

v2k_linux_bootstrap_try_mount_lvm() {
  local nbd_dev="$1" mnt="$2"
  v2k_has_lvm_tools || return 1

  local bn cfg
  [[ -n "${nbd_dev}" ]] || return 1
  bn="${nbd_dev##*/}"
  # [Isolation] global_filter ensures no PVID collisions during this serialized session
  cfg="devices { global_filter=[ \"a|^/dev/${bn}|\", \"r|.*|\" ] filter=[ \"a|^/dev/${bn}|\", \"r|.*|\" ] }"

  v2k_event INFO "linux_bootstrap" "" "lvm_debug_pre" \
    "$(v2k_linux_bootstrap_json \
      --arg nbd "${nbd_dev}" \
      --arg note "pre-activation snapshot" \
      --arg lsblk "$(v2k_linux_bootstrap_dbg_cmd lsblk -rn -o NAME,TYPE,SIZE,FSTYPE,UUID,MOUNTPOINT "${nbd_dev}")" \
      --arg blkid "$(v2k_linux_bootstrap_dbg_cmd blkid "${nbd_dev}")" \
      '{nbd:$nbd,note:$note,lsblk:$lsblk,blkid:$blkid}')"

  udevadm settle >/dev/null 2>&1 || true
  sleep 1

  # [Step 1 & 2] Refresh the cache and discover VGs directly.
  # Run the filtered LVM commands directly instead of waiting on lsblk-driven probing.
  # Retry a few times to absorb transient udev timing issues.
  
  local scan_out scan_rc vgs_out vgs_rc
  local attempt=0 max_retry=5
  local vgs=""

  while [[ "${attempt}" -lt "${max_retry}" ]]; do
      attempt=$((attempt+1))

      # 1. Explicit pvscan with cache refresh.
      # The device filter is already applied, so only the target NBD is scanned.
      v2k_linux_bootstrap_run_event "cmd_pvscan_direct" scan_out scan_rc -- \
         lvm pvscan --config "${cfg}" --cache --activate ay
      
      # 2. Explicit VGS lookup.
      # Use the structured report so diagnostics can never be parsed as a VG.
      v2k_linux_bootstrap_run_event "cmd_vgs_direct" vgs_out vgs_rc -- \
         lvm vgs --config "${cfg}" --reportformat json -o vg_name
      
      vgs="$(printf '%s' "${vgs_out}" \
        | v2k_linux_bootstrap_lvm_vg_names_from_report || true)"

      if [[ -n "${vgs}" ]]; then
          # Exit the retry loop once at least one VG is visible.
          v2k_event INFO "linux_bootstrap" "" "lvm_vg_found_retry" \
            "{\"attempt\":${attempt},\"vgs\":\"${vgs}\"}"
          break
      fi
      
      # If no VG is visible yet, wait briefly and try again.
      v2k_event WARN "linux_bootstrap" "" "lvm_scan_retry" \
        "{\"attempt\":${attempt},\"note\":\"waiting for lvm visibility\"}"
      sleep 2
      udevadm settle >/dev/null 2>&1 || true
  done

  local activated=0
  if [[ -n "${vgs}" ]]; then
      v2k_event INFO "linux_bootstrap" "" "lvm_vgs_found" "{\"vgs\":\"${vgs}\"}"
      
      # [Step 3] Activate (Safe due to global serialization)
      for vg in ${vgs}; do
          [[ -n "${vg}" ]] || continue

          # Output is populated indirectly by the event helper.
          # shellcheck disable=SC2034
          local activate_out="" activate_rc=0
          v2k_linux_bootstrap_run_event "cmd_vgchange_direct" activate_out activate_rc -- \
            lvm vgchange --config "${cfg}" -ay "${vg}"
          if [[ "${activate_rc}" -eq 0 ]]; then
              activated=1
          fi
      done
  else
      v2k_event WARN "linux_bootstrap" "" "lvm_no_vgs_found" \
        "{\"note\":\"vgscan found nothing on ${nbd_dev}\", \"scan_rc\":${scan_rc}}"
  fi

  v2k_event INFO "linux_bootstrap" "" "lvm_debug_post" \
    "$(v2k_linux_bootstrap_json \
      --argjson activated "${activated}" \
      --arg pvs "$(v2k_linux_bootstrap_dbg_cmd lvm pvs --config "${cfg}" --noheadings -o pv_name,pv_uuid,vg_name)" \
      --arg vgs "$(v2k_linux_bootstrap_dbg_cmd lvm vgs --config "${cfg}" --noheadings -o vg_name,vg_uuid,vg_attr)" \
      --arg lvs "$(v2k_linux_bootstrap_dbg_cmd lvm lvs --config "${cfg}" --noheadings -o lv_name,vg_name,lv_attr,lv_path)" \
      '{activated:$activated,pvs:$pvs,vgs:$vgs,lvs:$lvs}')"

  # [Step 4] Mount Logic
  local lvlist_raw
  lvlist_raw="$(lvm lvs --config "${cfg}" --noheadings -o vg_name,lv_name 2>/dev/null || true)"

  while read -r vg lvname; do
    vg="$(printf '%s' "${vg}" | awk '{$1=$1};1')"
    lvname="$(printf '%s' "${lvname}" | awk '{$1=$1};1')"
    [[ -n "${vg}" && -n "${lvname}" ]] || continue

    local lv="/dev/${vg}/${lvname}"
    
    if ! v2k_linux_bootstrap_wait_blockdev "${lv}" 10; then
      continue
    fi
    udevadm settle >/dev/null 2>&1 || true

    v2k_linux_bootstrap_umount_robust "${mnt}" --recursive >/dev/null 2>&1 || true

    if ! v2k_linux_bootstrap_owned_device "$lv" "$nbd_dev"; then
      v2k_event ERROR "linux_bootstrap" "" "foreign_lv_rejected" "{}"
      continue
    fi
    local mout mrc
    v2k_linux_bootstrap_run_event "mount_try_lv" mout mrc -- \
      v2k_linux_bootstrap_mount_robust "${lv}" "${mnt}" "ro"

    if [[ "${mrc}" -ne 0 ]]; then
      continue
    fi

    local has_identity=0
    if v2k_linux_guest_has_identity_markers "${mnt}"; then
      has_identity=1
    fi
    
    if [[ "${has_identity}" -eq 1 ]]; then
      v2k_linux_bootstrap_umount_robust "${mnt}" >/dev/null 2>&1 || true
      echo "${lv}"
      return 0
    fi
    v2k_linux_bootstrap_umount_robust "${mnt}" >/dev/null 2>&1 || true
  done < <(printf '%s\n' "${lvlist_raw}" | awk '{$1=$1}; NF>=2 {print $1, $2}')

  return 1
}

v2k_linux_bootstrap_lvm_deactivate() {
  # Deactivate any VGs activated from this nbd device only.
  local nbd_dev="$1"
  v2k_has_lvm_tools || return 0
  local bn cfg
  [[ -n "${nbd_dev}" ]] || return 0
  bn="${nbd_dev##*/}"
  cfg="devices { filter=[ \"a|^/dev/${bn}p[0-9]+$|\", \"a|^/dev/${bn}$|\", \"r|.*|\" ] }"
  lvm vgchange --config "${cfg}" -an >/dev/null 2>&1 || true
}

v2k_linux_bootstrap_enabled_default() {
  # Default policy:
  # - linuxGuest => enabled (unless explicitly disabled)
  # - others     => disabled
  if v2k_is_linux_guest; then
    return 0
  fi
  return 1
}

v2k_linux_bootstrap_initramfs() {
  local manifest="$1"

  # Best-effort toggle (default: fail cutover on bootstrap failure)
  : "${V2K_LINUX_BOOTSTRAP_BEST_EFFORT:=0}"

  if ! v2k_require_linux_bootstrap_deps; then
    v2k_event WARN "linux_bootstrap" "" "deps_missing" \
      "{\"note\":\"qemu-nbd/lsblk/mount/chroot required\",\"best_effort\":${V2K_LINUX_BOOTSTRAP_BEST_EFFORT}}"
    [[ "${V2K_LINUX_BOOTSTRAP_BEST_EFFORT}" == "1" ]] && return 0
    return 75
  fi

  local st fmt
  st="$(jq -r '.target.storage.type // "file"' "${manifest}" 2>/dev/null || echo "file")"
  fmt="$(jq -r '.target.format // "qcow2"' "${manifest}" 2>/dev/null || echo "qcow2")"

  if [[ "${st}" != "file" && "${st}" != "rbd" ]]; then
    v2k_event WARN "linux_bootstrap" "" "unsupported_storage_type" \
      "{\"storage_type\":\"${st}\",\"note\":\"current bootstrap supports file and rbd targets only\"}"
    [[ "${V2K_LINUX_BOOTSTRAP_BEST_EFFORT}" == "1" ]] && return 0
    return 76
  fi

  local root_input="" root_cleanup_cmd=""
  if ! v2k_linux_bootstrap_prepare_root_input "${manifest}" root_input root_cleanup_cmd; then
    [[ "${V2K_LINUX_BOOTSTRAP_BEST_EFFORT}" == "1" ]] && return 0
    return 77
  fi

  v2k_event INFO "linux_bootstrap" "" "phase_start" \
    "{\"disk0\":\"${root_input}\",\"format\":\"${fmt}\",\"storage\":\"${st}\"}"

  v2k_linux_bootstrap_one "${root_input}" "${fmt}"
  local rc=$?
  if [[ -n "${root_cleanup_cmd}" ]]; then
    eval "${root_cleanup_cmd}" >/dev/null 2>&1 || true
  fi
  if [[ "${rc}" -eq 0 ]]; then
    v2k_event INFO "linux_bootstrap" "" "phase_done" "{}"
    return 0
  fi

  v2k_event ERROR "linux_bootstrap" "" "phase_failed" "{\"code\":${rc}}"
  [[ "${V2K_LINUX_BOOTSTRAP_BEST_EFFORT}" == "1" ]] && return 0
  return "${rc}"
}


v2k_linux_bootstrap_prepare_root_input() {
  # Usage: v2k_linux_bootstrap_prepare_root_input <manifest> out_input out_cleanup_cmd
  local manifest="$1" out_input_name="$2" out_cleanup_name="$3"
  local st root_path size_bytes prepared_path cleanup_cmd
  st="$(jq -r '.target.storage.type // "file"' "${manifest}" 2>/dev/null || echo "file")"
  root_path="$(jq -r '.disks[0].transfer.target_path // empty' "${manifest}" 2>/dev/null || true)"

  if [[ -z "${root_path}" || "${root_path}" == "null" ]]; then
    v2k_event ERROR "linux_bootstrap" "" "root_image_missing" \
      "{\"path\":\"${root_path}\"}"
    return 1
  fi

  case "${st}" in
    file)
      if [[ ! -f "${root_path}" ]]; then
        v2k_event ERROR "linux_bootstrap" "" "root_image_missing" \
          "{\"path\":\"${root_path}\"}"
        return 1
      fi
      prepared_path="${root_path}"
      cleanup_cmd=""
      ;;
    rbd)
      size_bytes="$(jq -r '.disks[0].size_bytes // 0' "${manifest}" 2>/dev/null || echo 0)"
      prepare_target_device --kind rbd-mapped --path "${root_path}" --size-bytes "${size_bytes}" >/dev/null
      prepared_path="${V2K_TARGET_BLOCKDEV:-}"
      cleanup_cmd="${V2K_TARGET_CLEANUP_CMD:-}"
      if [[ -z "${prepared_path}" || ! -b "${prepared_path}" ]]; then
        v2k_event ERROR "linux_bootstrap" "" "root_blockdev_missing" \
          "{\"path\":\"${root_path}\",\"prepared\":\"${prepared_path}\"}"
        return 1
      fi
      ;;
    *)
      v2k_event WARN "linux_bootstrap" "" "unsupported_storage_type" \
        "{\"storage_type\":\"${st}\",\"note\":\"current bootstrap supports file and rbd targets only\"}"
      return 1
      ;;
  esac

  printf -v "${out_input_name}" '%s' "${prepared_path}"
  printf -v "${out_cleanup_name}" '%s' "${cleanup_cmd}"
}
v2k_linux_bootstrap_one() {
  local img="$1"
  local format="$2"

  # [NEW] Ensure NBD module is loaded (Auto-recovery after reboot)
  if ! lsmod | grep -q "^nbd"; then
      v2k_event INFO "linux_bootstrap" "" "loading_nbd_module" "{}"
      modprobe nbd max_part=16
      udevadm settle
  fi

  local nbd_dev=""
  local mnt=""
  local bootmnt=""
  local lvm_sysdir=""
  local old_lvm_system_dir=""
  local had_old_lvm_system_dir=0
  mnt="$(mktemp -d /tmp/v2k_root.XXXXXX)"
  bootmnt="$(mktemp -d /tmp/v2k_boot.XXXXXX)"

  # [Global Lock Variable]
  V2K_BOOTSTRAP_LOCK_FD=""

  cleanup() {
    set +e
    v2k_event INFO "linux_bootstrap" "" "cleanup_start" \
      "$(v2k_linux_bootstrap_json \
        --arg nbd "${nbd_dev:-}" \
        --arg mnt "${mnt:-}" \
        --arg bootmnt "${bootmnt:-}" \
        '{nbd:$nbd,mnt:$mnt,bootmnt:$bootmnt}')"

    # [STEP 1] Unmount Filesystems
    if [[ -n "${mnt:-}" ]]; then
      v2k_linux_bootstrap_umount_robust "${mnt}/dev"  --recursive >/dev/null 2>&1 || true
      v2k_linux_bootstrap_umount_robust "${mnt}/proc" --recursive >/dev/null 2>&1 || true
      v2k_linux_bootstrap_umount_robust "${mnt}/sys"  --recursive >/dev/null 2>&1 || true
      v2k_linux_bootstrap_umount_robust "${mnt}/run"  --recursive >/dev/null 2>&1 || true
      v2k_linux_bootstrap_umount_robust "${mnt}/boot" --recursive >/dev/null 2>&1 || true
      v2k_linux_bootstrap_umount_robust "${mnt}"      --recursive >/dev/null 2>&1 || true
    fi
    if [[ -n "${bootmnt:-}" ]]; then
      v2k_linux_bootstrap_umount_robust "${bootmnt}"  --recursive >/dev/null 2>&1 || true
    fi

    # [STEP 2] Deactivate LVM & Targeted DM Cleanup
    if [[ -n "${nbd_dev:-}" ]]; then
      local bn cfg lvm_out lvm_rc
      bn="${nbd_dev##*/}"
      # Target ONLY this NBD for deactivation
      cfg="devices { global_filter=[ \"a|^/dev/${bn}|\", \"r|.*|\" ] filter=[ \"a|^/dev/${bn}|\", \"r|.*|\" ] }"

      v2k_linux_bootstrap_run_event "cmd_lvm_vgchange_deactivate" lvm_out lvm_rc -- \
        lvm vgchange --config "${cfg}" -an

      # 1. Remove DM holders that still reference this NBD device.
      for holder in /sys/block/${bn}/holders/*; do
          if [[ -e "${holder}" ]]; then
              local dm_name
              dm_name="$(basename "${holder}")"
              dmsetup remove --force "${dm_name}" >/dev/null 2>&1 || true
          fi
      done

      # 2. Do not sweep global rl-* mappings here; that can impact other concurrent VMs.
      #    Device-mapper cleanup must stay scoped to holders of the current bootstrap NBD only.
      : # intentionally no global /dev/mapper/rl-* cleanup
    fi

    # [STEP 3] Remove Reservation Lock
    if [[ -n "${nbd_dev:-}" ]]; then
        local base lock_dir
        base="${nbd_dev##*/}"
        lock_dir="/var/lock/ablestack-v2k/reservations/${base}.lock.d"
        rm -rf "${lock_dir}" >/dev/null 2>&1 || true
    fi

    # [STEP 4] Disconnect NBD & WAIT for Removal
    if [[ -n "${nbd_dev:-}" ]]; then
      local bn pid sys_pid attempt=0 max_attempts=5
      bn="${nbd_dev##*/}"
      sys_pid="/sys/block/${bn}/pid"

      while [[ "${attempt}" -lt "${max_attempts}" ]]; do
        attempt=$((attempt+1))
        qemu-nbd -d "${nbd_dev}" >/dev/null 2>&1 || true
        udevadm settle >/dev/null 2>&1 || true
        sleep 0.5
        pid="$(cat "${sys_pid}" 2>/dev/null || echo "")"
        if [[ -z "${pid}" || "${pid}" == "0" ]]; then break; fi
        kill -TERM "${pid}" >/dev/null 2>&1 || true
        sleep 0.5
        kill -KILL "${pid}" >/dev/null 2>&1 || true
      done
      
      # Wait for nodes to disappear
      local wait_attempt=0
      while ls "${nbd_dev}"p* >/dev/null 2>&1; do
          wait_attempt=$((wait_attempt+1))
          if [[ "${wait_attempt}" -gt 20 ]]; then
              udevadm trigger --action=remove "${nbd_dev}" >/dev/null 2>&1 || true
              break
          fi
          sleep 0.5
      done
      udevadm settle >/dev/null 2>&1 || true

      local remaining_size
      remaining_size="$(v2k_linux_bootstrap_nbd_size_bytes "${nbd_dev}")"
      pid="$(cat "${sys_pid}" 2>/dev/null || echo "")"
      if [[ "${remaining_size}" -gt 0 || ( -n "${pid}" && "${pid}" != "0" ) ]]; then
        v2k_event ERROR "linux_bootstrap" "" "qemu_nbd_disconnect_incomplete" \
          "$(v2k_linux_bootstrap_json \
            --arg nbd "${nbd_dev}" \
            --arg pid "${pid}" \
            --argjson size_bytes "${remaining_size}" \
            '{nbd:$nbd,pid:$pid,size_bytes:$size_bytes}')"
      else
        v2k_event INFO "linux_bootstrap" "" "qemu_nbd_disconnect_done" \
          "$(v2k_linux_bootstrap_json \
            --arg nbd "${nbd_dev}" \
            '{nbd:$nbd}')"
      fi
      
      # --------------------------------------------------------
      # [CRITICAL FIX] Post-Disconnect Cache Wipe
      # Now that the NBD device is GONE, we must tell LVM to scan
      # and realize it's gone. This removes the "Ghost" entry.
      # We use a filter that accepts NBDs so LVM *looks* for them,
      # finds nothing, and updates the cache to "missing".
      # --------------------------------------------------------
      local refresh_cfg="devices { filter=[ \"a|^/dev/${bn}(p[0-9]+)?$|\", \"r|.*|\" ] }"
      lvm pvscan --config "${refresh_cfg}" --cache >/dev/null 2>&1 || true
      # --------------------------------------------------------
    fi

    if [[ -n "${lvm_sysdir:-}" ]]; then
      rm -rf "${lvm_sysdir}" >/dev/null 2>&1 || true
    fi
    if [[ "${had_old_lvm_system_dir:-0}" -eq 1 ]]; then
      export LVM_SYSTEM_DIR="${old_lvm_system_dir:-}"
    else
      unset LVM_SYSTEM_DIR >/dev/null 2>&1 || true
    fi
    rm -rf "${mnt:-}" "${bootmnt:-}" >/dev/null 2>&1 || true

    # [STEP 5] Release Global Lock
    if [[ -n "${V2K_BOOTSTRAP_LOCK_FD}" ]]; then
        v2k_event INFO "linux_bootstrap" "" "global_lock_release" "{}"
        flock -u "${V2K_BOOTSTRAP_LOCK_FD}" 2>/dev/null || true
        eval "exec ${V2K_BOOTSTRAP_LOCK_FD}>&-" || true
        V2K_BOOTSTRAP_LOCK_FD=""
    fi

    v2k_event INFO "linux_bootstrap" "" "cleanup_done" \
      "$(v2k_linux_bootstrap_json \
        --arg nbd "${nbd_dev:-}" \
        --arg mnt "${mnt:-}" \
        --arg bootmnt "${bootmnt:-}" \
        '{nbd:$nbd,mnt:$mnt,bootmnt:$bootmnt}')"
  }
  trap cleanup EXIT INT TERM

  finish() {
    local _rc="${1:-0}"
    cleanup
    trap - EXIT INT TERM
    return "${_rc}"
  }

  # ------------------------------------------------------------
  # [GLOBAL SERIALIZATION START]
  local lock_file="/var/lock/ablestack-v2k/linux_bootstrap_global.lock"
  mkdir -p "$(dirname "${lock_file}")"
  local lock_fd
  eval "exec {lock_fd}>${lock_file}"
  
  v2k_event INFO "linux_bootstrap" "" "global_lock_wait" "{}"
  if ! flock -x -w 1200 "${lock_fd}"; then
      v2k_event ERROR "linux_bootstrap" "" "global_lock_timeout" "{}"
      eval "exec ${lock_fd}>&-"
      finish 89
      return $?
  fi
  V2K_BOOTSTRAP_LOCK_FD="${lock_fd}"
  v2k_event INFO "linux_bootstrap" "" "global_lock_acquired" "{}"
  
  # ------------------------------------------------------------
  # [SAFE PRE-FLIGHT CLEANUP]
  # Only inspect the bootstrap-reserved NBD range to avoid interfering with sync jobs.
  # ------------------------------------------------------------
  v2k_event INFO "linux_bootstrap" "" "preflight_safe_cleanup" "{}"

  local bootstrap_range bootstrap_start bootstrap_end
  bootstrap_range="${V2K_LINUX_BOOTSTRAP_NBD_RANGE:-8-15}"
  bootstrap_start="${bootstrap_range%-*}"
  bootstrap_end="${bootstrap_range#*-}"
  [[ "${bootstrap_start}" =~ ^[0-9]+$ && "${bootstrap_end}" =~ ^[0-9]+$ ]] || { bootstrap_start=8; bootstrap_end=15; }

  local bootstrap_alt=''
  local bootstrap_i
  for ((bootstrap_i=bootstrap_start; bootstrap_i<=bootstrap_end; bootstrap_i++)); do
      [[ -n "${bootstrap_alt}" ]] && bootstrap_alt+="|"
      bootstrap_alt+="nbd${bootstrap_i}"

      local z_bn="nbd${bootstrap_i}"
      local z_nbd_path="/sys/class/block/${z_bn}"
      local z_dev="/dev/${z_bn}"
      local z_pid_file="${z_nbd_path}/pid"
      local z_lock_dir z_lock_owner
      z_lock_dir="${V2K_NBD_LOCK_ROOT}/${z_bn}.lock.d"
      if [[ -d "${z_lock_dir}" ]]; then
          z_lock_owner="$(cat "${z_lock_dir}/pid" 2>/dev/null || true)"
          if [[ -n "${z_lock_owner}" && "${z_lock_owner}" != "$$" ]]; then
              v2k_event INFO "linux_bootstrap" "" "preflight_skip_reserved_nbd" "{\"nbd\":\"${z_bn}\",\"owner\":\"${z_lock_owner}\"}"
              continue
          fi
      fi
      [[ -d "${z_nbd_path}" ]] || continue

      # 1. Check if active process exists
      if [[ -f "${z_pid_file}" ]]; then
          local z_pid
          z_pid="$(cat "${z_pid_file}" 2>/dev/null || echo "")"
          if [[ -n "${z_pid}" && "${z_pid}" != "0" ]]; then
              if kill -0 "${z_pid}" 2>/dev/null; then
                  continue # Process is alive, skip
              fi
          fi
      fi

      # 2. Process is dead. Remove DM holders first.
      if [[ -d "${z_nbd_path}/holders" ]]; then
          for holder in "${z_nbd_path}/holders/"*; do
              if [[ -e "${holder}" ]]; then
                  local dm_name
                  dm_name="$(basename "${holder}")"
                  v2k_event WARN "linux_bootstrap" "" "removing_stale_dm" "{\"nbd\":\"${z_bn}\",\"dm\":\"${dm_name}\"}"
                  dmsetup remove --force "${dm_name}" >/dev/null 2>&1 || true
              fi
          done
      fi

      # 3. Clean up the zombie NBD itself
      if ls "${z_dev}"p* >/dev/null 2>&1; then
          local wipe_cfg="devices { global_filter=[ \"a|^/dev/${z_bn}|\", \"r|.*|\" ] filter=[ \"a|^/dev/${z_bn}|\", \"r|.*|\" ] }"
          lvm vgchange --config "${wipe_cfg}" -an >/dev/null 2>&1 || true
          qemu-nbd -d "${z_dev}" >/dev/null 2>&1 || true
      fi
  done

  # 4. Bootstrap-range cache refresh only.
  local pre_refresh_cfg="devices { filter=[ \"a|^/dev/(${bootstrap_alt})(p[0-9]+)?$|\", \"r|.*|\" ] }"
  lvm pvscan --config "${pre_refresh_cfg}" --cache >/dev/null 2>&1 || true
  
  udevadm settle >/dev/null 2>&1 || true
  sleep 0.5
  # ------------------------------------------------------------
 
  nbd_dev="$(v2k_linux_bootstrap_pick_nbd || true)"
  if [[ -z "${nbd_dev}" ]]; then
    v2k_event ERROR "linux_bootstrap" "" "no_free_nbd" "{}"
    finish 78
    return $?
  fi

  local connect_rc=0
  v2k_linux_bootstrap_connect_nbd "${img}" "${format}" "${nbd_dev}" || connect_rc=$?
  if [[ "${connect_rc}" -ne 0 ]]; then
    finish "${connect_rc}"
    return $?
  fi

  # -----------------------------------------------------------------------------
  # [FIX] Host LVM/udev Interference Mitigation (Rocky Linux Fix)
  # Stop host udev/LVM from auto-activating the guest rl VG as soon as the NBD is connected.
  # -----------------------------------------------------------------------------
  udevadm settle >/dev/null 2>&1 || true
  
  # 1. Immediately deactivate any VG activated from this NBD device.
  lvm vgchange --config "devices { filter=[ \"a|^${nbd_dev}|\", \"r|.*|\" ] }" -an >/dev/null 2>&1 || true

  # 2. Force-remove Device Mapper holders created by accidental host-side activation.
  # This avoids conflicts such as duplicate /dev/mapper/rl-root names.
  local bn_fix
  bn_fix="${nbd_dev##*/}"
  for holder in /sys/block/${bn_fix}/holders/*; do
      if [[ -e "${holder}" ]]; then
          local dm_name
          dm_name="$(basename "${holder}")"
          dmsetup remove --force "${dm_name}" >/dev/null 2>&1 || true
      fi
  done

  # 3. Refresh the LVM cache so the host stops treating the guest device as active.
  lvm pvscan --config "devices { filter=[ \"a|^${nbd_dev}|\", \"r|.*|\" ] }" --cache >/dev/null 2>&1 || true
  # -----------------------------------------------------------------------------

  local pout prc
  v2k_linux_bootstrap_run_event "cmd_partprobe" pout prc -- partprobe "${nbd_dev}"
  
  # [Partition Wait Loop]
  local pt_attempt=0
  while [[ "${pt_attempt}" -lt 20 ]]; do
      udevadm settle >/dev/null 2>&1 || true
      if ls "${nbd_dev}"p* >/dev/null 2>&1; then
          break
      fi
      if lsblk -rn "${nbd_dev}" 2>/dev/null | grep -q "part"; then
          sleep 0.5
      else
          break
      fi
      pt_attempt=$((pt_attempt+1))
  done

  if v2k_has_lvm_tools; then
    if [[ -n "${LVM_SYSTEM_DIR-}" ]]; then
      had_old_lvm_system_dir=1
      old_lvm_system_dir="${LVM_SYSTEM_DIR}"
    else
      had_old_lvm_system_dir=0
      old_lvm_system_dir=""
    fi
    lvm_sysdir="$(mktemp -d /tmp/v2k_lvm.XXXXXX)"
    chmod 700 "${lvm_sysdir}" >/dev/null 2>&1 || true
    export LVM_SYSTEM_DIR="${lvm_sysdir}"
  fi

  local root_dev=""
  local root_is_lvm=0
  root_dev="$(v2k_linux_bootstrap_try_mount_partitions "${nbd_dev}" "${mnt}" || true)"
  if [[ -z "${root_dev}" ]]; then
    root_dev="$(v2k_linux_bootstrap_try_mount_lvm "${nbd_dev}" "${mnt}" || true)"
    [[ -n "${root_dev}" ]] && root_is_lvm=1
  fi
  if [[ -z "${root_dev}" ]]; then
    v2k_event ERROR "linux_bootstrap" "" "root_partition_not_found" "{\"nbd\":\"${nbd_dev}\",\"note\":\"no distro identity markers found on partitions or LVM LVs\"}"
    finish 80
    return $?
  fi

  local rout rrc
  v2k_linux_bootstrap_wait_blockdev "${root_dev}" 5 || true
  if ! v2k_linux_bootstrap_owned_device "$root_dev" "$nbd_dev"; then
    v2k_event ERROR "linux_bootstrap" "" "foreign_root_rejected" "{}"
    finish 80
    return $?
  fi
  v2k_linux_bootstrap_run_event "mount_root_rw" rout rrc -- \
    v2k_linux_bootstrap_mount_robust "${root_dev}" "${mnt}" "rw"
  if [[ "${rrc}" -ne 0 ]]; then
    v2k_event ERROR "linux_bootstrap" "" "mount_root_failed" \
      "{\"dev\":\"${root_dev}\",\"rc\":${rrc}}"
    finish 81
    return $?
  fi

  if [[ -f "${mnt}/etc/fstab" ]]; then
    local boot_src
    boot_src="$(awk '$2=="/boot"{print $1}' "${mnt}/etc/fstab" 2>/dev/null | head -n1 || true)"
    if [[ -n "${boot_src}" ]]; then
      mkdir -p "${mnt}/boot"
      if [[ "${boot_src}" =~ ^UUID= ]]; then
        local uuid="${boot_src#UUID=}"
        boot_src=""
        local p
        for p in "${nbd_dev}"p*; do
           [[ -b "$p" ]] || continue
           local puuid
           puuid="$(blkid -o value -s UUID "$p" 2>/dev/null || true)"
           if [[ "${puuid}" == "${uuid}" ]]; then
              boot_src="$p"
              break
           fi
        done
      fi
      if [[ -b "${boot_src}" ]]; then
        local bout brc
        v2k_linux_bootstrap_wait_blockdev "${boot_src}" 5 || true
        if ! v2k_linux_bootstrap_owned_device "$boot_src" "$nbd_dev"; then
          v2k_event ERROR "linux_bootstrap" "" "foreign_boot_rejected" "{}"
          finish 81
          return $?
        fi
        v2k_linux_bootstrap_run_event "mount_boot_rw" bout brc -- \
          v2k_linux_bootstrap_mount_robust "${boot_src}" "${mnt}/boot" "rw"
      else
        v2k_event WARN "linux_bootstrap" "" "boot_partition_not_found_on_nbd" "{}"
      fi
    fi
  fi

  v2k_event INFO "linux_bootstrap" "" "root_mounted" "{\"root_part\":\"${root_dev}\"}"

  v2k_linux_bootstrap_rebuild_initramfs "${mnt}" "${nbd_dev}" "${root_is_lvm}"
  local rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    finish "${rc}"
    return $?
  fi

  sync
  
  finish 0
  return $?
}

v2k_linux_bootstrap_kernel_release_valid() {
  local kver="${1:-}"
  [[ -n "${kver}" && "${kver}" =~ ^[A-Za-z0-9._+~-]+$ ]]
}

v2k_linux_bootstrap_module_root() {
  local rootmnt="$1"
  local root_resolved="" candidate="" candidate_resolved=""

  root_resolved="$(readlink -f -- "${rootmnt}" 2>/dev/null || true)"
  [[ -n "${root_resolved}" ]] || return 1
  for candidate in "${rootmnt}/usr/lib/modules" "${rootmnt}/lib/modules"; do
    [[ -d "${candidate}" ]] || continue
    candidate_resolved="$(readlink -f -- "${candidate}" 2>/dev/null || true)"
    case "${candidate_resolved}" in
      "${root_resolved}"/*)
        printf '%s\n' "${candidate_resolved}"
        return 0
        ;;
    esac
  done
  return 1
}

v2k_linux_bootstrap_kernel_has_evidence() {
  local rootmnt="$1"
  local kver="$2"
  local module_root=""
  module_root="$(v2k_linux_bootstrap_module_root "${rootmnt}" 2>/dev/null || true)"
  [[ ( -n "${module_root}" && -d "${module_root}/${kver}" ) \
    || -e "${rootmnt}/boot/vmlinuz-${kver}" \
    || -e "${rootmnt}/boot/initramfs-${kver}.img" ]]
}

v2k_linux_bootstrap_default_kernel() {
  local rootmnt="$1"
  local default_path="" default_kver=""
  local kernel_link kernel_target
  local grubenv saved_entry bls_file linux_path

  default_path="$(
    chroot "${rootmnt}" /bin/bash -lc \
      'command -v grubby >/dev/null 2>&1 && grubby --default-kernel' \
      2>/dev/null || true
  )"
  default_path="${default_path%%$'\n'*}"
  if [[ -n "${default_path}" ]]; then
    default_kver="${default_path##*/}"
    default_kver="${default_kver#vmlinuz-}"
    if v2k_linux_bootstrap_kernel_release_valid "${default_kver}" \
        && v2k_linux_bootstrap_kernel_has_evidence "${rootmnt}" "${default_kver}"; then
      printf '%s\n' "${default_kver}"
      return 0
    fi
  fi

  # Debian/Ubuntu maintain /vmlinuz (and sometimes /boot/vmlinuz) as the
  # selected kernel symlink. Read only the link basename; resolving an
  # absolute guest symlink with host readlink -f would escape the guest root.
  for kernel_link in "${rootmnt}/vmlinuz" "${rootmnt}/boot/vmlinuz"; do
    [[ -L "${kernel_link}" ]] || continue
    kernel_target="$(readlink -- "${kernel_link}" 2>/dev/null || true)"
    default_kver="${kernel_target##*/}"
    default_kver="${default_kver#vmlinuz-}"
    if v2k_linux_bootstrap_kernel_release_valid "${default_kver}" \
        && v2k_linux_bootstrap_kernel_has_evidence "${rootmnt}" "${default_kver}"; then
      printf '%s\n' "${default_kver}"
      return 0
    fi
  done

  while IFS= read -r grubenv; do
    saved_entry="$(sed -n 's/^saved_entry=//p' "${grubenv}" 2>/dev/null | tail -n1 || true)"
    saved_entry="${saved_entry%\"}"
    saved_entry="${saved_entry#\"}"
    [[ -n "${saved_entry}" ]] || continue
    bls_file="${rootmnt}/boot/loader/entries/${saved_entry%.conf}.conf"
    [[ -f "${bls_file}" ]] || continue
    linux_path="$(awk '$1=="linux" || $1=="linuxefi" {print $2; exit}' "${bls_file}" 2>/dev/null || true)"
    default_kver="${linux_path##*/}"
    default_kver="${default_kver#vmlinuz-}"
    if v2k_linux_bootstrap_kernel_release_valid "${default_kver}" \
        && v2k_linux_bootstrap_kernel_has_evidence "${rootmnt}" "${default_kver}"; then
      printf '%s\n' "${default_kver}"
      return 0
    fi
  done < <(
    find "${rootmnt}/boot" -type f -name grubenv -print 2>/dev/null \
      | LC_ALL=C sort
  )

  return 1
}

v2k_linux_bootstrap_kernel_candidates() {
  local rootmnt="$1"
  local path name kver module_root=""
  module_root="$(v2k_linux_bootstrap_module_root "${rootmnt}" 2>/dev/null || true)"

  {
    if [[ -n "${module_root}" ]]; then
      find "${module_root}" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null
    fi
    if [[ -d "${rootmnt}/boot" ]]; then
      find "${rootmnt}/boot" -maxdepth 1 \
        \( -type f -o -type l \) -name 'vmlinuz-*' -printf '%f\n' 2>/dev/null \
        | sed 's/^vmlinuz-//'
    fi
    if [[ -d "${rootmnt}/boot/loader/entries" ]]; then
      while IFS= read -r path; do
        name="$(awk '$1=="linux" || $1=="linuxefi" {print $2; exit}' "${path}" 2>/dev/null || true)"
        kver="${name##*/}"
        printf '%s\n' "${kver#vmlinuz-}"
      done < <(
        find "${rootmnt}/boot/loader/entries" -maxdepth 1 -type f -name '*.conf' -print 2>/dev/null \
          | LC_ALL=C sort
      )
    fi
  } | while IFS= read -r kver; do
    if v2k_linux_bootstrap_kernel_release_valid "${kver}" \
        && v2k_linux_bootstrap_kernel_has_evidence "${rootmnt}" "${kver}"; then
      printf '%s\n' "${kver}"
    fi
  done | LC_ALL=C sort -Vu
}

v2k_linux_bootstrap_select_kernel() {
  local rootmnt="$1"
  local default_kver="" selected_kver=""

  default_kver="$(v2k_linux_bootstrap_default_kernel "${rootmnt}" 2>/dev/null || true)"
  if [[ -n "${default_kver}" ]]; then
    printf '%s\t%s\n' "${default_kver}" "bootloader_default"
    return 0
  fi

  selected_kver="$(
    v2k_linux_bootstrap_kernel_candidates "${rootmnt}" \
      | LC_ALL=C sort -V \
      | tail -n1
  )"
  if [[ -n "${selected_kver}" ]]; then
    printf '%s\t%s\n' "${selected_kver}" "highest_version"
    return 0
  fi

  return 1
}

v2k_linux_bootstrap_verify_initramfs_virtio() {
  local rootmnt="$1"
  local kver="$2"
  local image="$3"
  local command_event="$4"
  local verify_output="" verify_rc=0 module_summary="" module_event_json=""
  local effective_output="" module_root="" builtin_file="" module=""
  local missing_count=4 summary_failed=0

  v2k_linux_bootstrap_run_event "${command_event}" verify_output verify_rc -- \
    chroot "${rootmnt}" /bin/bash -lc \
      "lsinitrd '${image}' | grep -E 'virtio_(pci|blk|scsi)|scsi_mod'"

  effective_output="${verify_output}"
  module_root="$(v2k_linux_bootstrap_module_root "${rootmnt}" 2>/dev/null || true)"
  builtin_file="${module_root}/${kver}/modules.builtin"
  if [[ -n "${module_root}" && -s "${builtin_file}" ]]; then
    for module in virtio_pci virtio_scsi virtio_blk scsi_mod; do
      if grep -Eq "/${module}\.ko(\.(gz|xz|zst))?$" "${builtin_file}" 2>/dev/null; then
        effective_output+=$'\n'"${module} (built-in)"
      fi
    done
  fi

  if ! module_summary="$(jq -nc \
      --arg output "${effective_output}" \
      --argjson modules '["virtio_pci","virtio_scsi","virtio_blk","scsi_mod"]' \
      '
        reduce $modules[] as $mod (
          {present:[],missing:[]};
          if ($output | contains($mod)) then
            .present += [$mod]
          else
            .missing += [$mod]
          end
        )
      ' 2>/dev/null)"; then
    summary_failed=1
    module_summary='{"present":[],"missing":["virtio_pci","virtio_scsi","virtio_blk","scsi_mod"],"error":"summary_failed"}'
    v2k_event WARN "linux_bootstrap" "" "initramfs_virtio_summary_failed" \
      "$(v2k_linux_bootstrap_json \
        --arg kver "${kver}" \
        --arg image "${image}" \
        '{kver:$kver,image:$image,note:"module summary generation failed; explicit verification controls success"}')"
  fi
  missing_count="$(printf '%s' "${module_summary}" | jq -r '.missing | length' 2>/dev/null || echo 4)"
  module_event_json="$(jq -nc \
    --arg kver "${kver}" \
    --arg image "${image}" \
    --arg command_event "${command_event}" \
    --argjson modules "${module_summary}" \
    '{
      kver:$kver,
      image:$image,
      command_event:$command_event,
      present:($modules.present // []),
      missing:($modules.missing // []),
      summary_error:($modules.error // null)
    }' 2>/dev/null || printf '%s' \
      "{\"kver\":\"${kver}\",\"image\":\"${image}\",\"present\":[],\"missing\":[],\"summary_error\":\"event_failed\"}")"
  v2k_event INFO "linux_bootstrap" "" "initramfs_virtio_modules" "${module_event_json}"

  if [[ "${V2K_JSON_OUT:-0}" -ne 1 ]]; then
    local present_modules missing_modules
    present_modules="$(printf '%s' "${module_summary}" | jq -r '.present | if length > 0 then join(", ") else "none" end' 2>/dev/null || echo "unknown")"
    missing_modules="$(printf '%s' "${module_summary}" | jq -r '.missing | if length > 0 then join(", ") else "none" end' 2>/dev/null || echo "unknown")"
    echo "[v2k] Initramfs virtio modules present: ${present_modules}"
    echo "[v2k] Initramfs virtio modules missing: ${missing_modules}"
  fi

  [[ "${summary_failed}" -eq 0 && "${verify_rc}" -eq 0 && "${missing_count}" -eq 0 ]]
}

v2k_linux_bootstrap_verify_initramfs_lvm() {
  local rootmnt="$1"
  local kver="$2"
  local image="$3"
  local command_event="$4"
  local verify_output="" verify_rc=0 effective_output=""
  local module_root="" builtin_file=""
  local lvm_present=0 dm_present=0 devices_file_embedded=0

  v2k_linux_bootstrap_run_event "${command_event}" verify_output verify_rc -- \
    chroot "${rootmnt}" /bin/bash -lc \
      "lsinitrd '${image}' | grep -E '(^|/)(lvm|dmsetup)([[:space:]/.-]|$)|dm[-_]mod|dracut modules|system\\.devices'"

  effective_output="${verify_output}"
  module_root="$(v2k_linux_bootstrap_module_root "${rootmnt}" 2>/dev/null || true)"
  builtin_file="${module_root}/${kver}/modules.builtin"
  if [[ -n "${module_root}" && -s "${builtin_file}" ]] \
      && grep -Eq '/dm[-_]mod\.ko(\.(gz|xz|zst))?$' "${builtin_file}" 2>/dev/null; then
    effective_output+=$'\n'"dm_mod (built-in)"
  fi

  if grep -Eq \
      '(^|[[:space:]/])(lvm|lvm\.static)([[:space:]]|$| -> )|usr/(sbin|bin)/lvm([[:space:]]|$)' \
      <<< "${effective_output}"; then
    lvm_present=1
  fi
  if grep -Eq 'dm[-_]mod(\.ko)?|dm_mod \(built-in\)' <<< "${effective_output}"; then
    dm_present=1
  fi
  if grep -Fq 'system.devices' <<< "${effective_output}"; then
    devices_file_embedded=1
  fi

  v2k_event INFO "linux_bootstrap" "" "initramfs_lvm_stack" \
    "$(v2k_linux_bootstrap_json \
      --arg kver "${kver}" \
      --arg image "${image}" \
      --arg command_event "${command_event}" \
      --argjson command_rc "${verify_rc}" \
      --argjson lvm_present "${lvm_present}" \
      --argjson dm_present "${dm_present}" \
      --argjson devices_file_embedded "${devices_file_embedded}" \
      '{kver:$kver,image:$image,command_event:$command_event,command_rc:$command_rc,lvm_present:$lvm_present,dm_mod_present:$dm_present,system_devices_embedded:$devices_file_embedded}')"

  if [[ "${V2K_JSON_OUT:-0}" -ne 1 ]]; then
    echo "[v2k] Initramfs LVM stack: lvm=${lvm_present}, dm_mod=${dm_present}, system.devices=${devices_file_embedded}"
  fi

  [[ "${verify_rc}" -eq 0 \
    && "${lvm_present}" -eq 1 \
    && "${dm_present}" -eq 1 \
    && "${devices_file_embedded}" -eq 0 ]]
}

v2k_linux_bootstrap_verify_initramfs_tools() {
  # Verify a Debian/Ubuntu initramfs-tools image before it replaces the active
  # initrd. lsinitramfs is used instead of the dracut-specific lsinitrd.
  local rootmnt="$1"
  local kver="$2"
  local image="$3"
  local command_event="$4"
  local require_lvm="${5:-0}"
  local verify_output="" verify_rc=0 effective_output=""
  local module_root="" builtin_file="" module=""
  local module_summary="" summary_failed=0 missing_count=4
  local lvm_present=0 dm_present=0

  v2k_linux_bootstrap_run_event "${command_event}" verify_output verify_rc -- \
    chroot "${rootmnt}" /bin/bash -lc \
      "lsinitramfs '${image}' | grep -E 'virtio_(pci|blk|scsi)|scsi_mod|dm[-_]mod|(^|/)(lvm|dmsetup)([[:space:]/.-]|$)|scripts/.*/lvm'"

  effective_output="${verify_output}"
  module_root="$(v2k_linux_bootstrap_module_root "${rootmnt}" 2>/dev/null || true)"
  builtin_file="${module_root}/${kver}/modules.builtin"
  if [[ -n "${module_root}" && -s "${builtin_file}" ]]; then
    for module in virtio_pci virtio_scsi virtio_blk scsi_mod; do
      if grep -Eq "/${module}\.ko(\.(gz|xz|zst))?$" "${builtin_file}" 2>/dev/null; then
        effective_output+=$'\n'"${module} (built-in)"
      fi
    done
    if grep -Eq '/dm[-_]mod\.ko(\.(gz|xz|zst))?$' "${builtin_file}" 2>/dev/null; then
      effective_output+=$'\n'"dm_mod (built-in)"
    fi
  fi

  if ! module_summary="$(jq -nc \
      --arg output "${effective_output}" \
      --argjson modules '["virtio_pci","virtio_scsi","virtio_blk","scsi_mod"]' \
      '
        reduce $modules[] as $mod (
          {present:[],missing:[]};
          if ($output | contains($mod)) then
            .present += [$mod]
          else
            .missing += [$mod]
          end
        )
      ' 2>/dev/null)"; then
    summary_failed=1
    module_summary='{"present":[],"missing":["virtio_pci","virtio_scsi","virtio_blk","scsi_mod"],"error":"summary_failed"}'
  fi
  missing_count="$(printf '%s' "${module_summary}" | jq -r '.missing | length' 2>/dev/null || echo 4)"

  if grep -Eq \
      '(^|[[:space:]/])(lvm|lvm\.static)([[:space:]]|$| -> )|usr/(sbin|bin)/lvm([[:space:]]|$)|scripts/.*/lvm' \
      <<< "${effective_output}"; then
    lvm_present=1
  fi
  if grep -Eq 'dm[-_]mod(\.ko)?|dm_mod \(built-in\)' <<< "${effective_output}"; then
    dm_present=1
  fi

  v2k_event INFO "linux_bootstrap" "" "initramfs_tools_stack" \
    "$(v2k_linux_bootstrap_json \
      --arg kver "${kver}" \
      --arg image "${image}" \
      --arg command_event "${command_event}" \
      --argjson command_rc "${verify_rc}" \
      --argjson modules "${module_summary}" \
      --argjson require_lvm "${require_lvm}" \
      --argjson lvm_present "${lvm_present}" \
      --argjson dm_present "${dm_present}" \
      '{kver:$kver,image:$image,command_event:$command_event,command_rc:$command_rc,present:($modules.present // []),missing:($modules.missing // []),summary_error:($modules.error // null),require_lvm:$require_lvm,lvm_present:$lvm_present,dm_mod_present:$dm_present}')"

  if [[ "${V2K_JSON_OUT:-0}" -ne 1 ]]; then
    local present_modules missing_modules
    present_modules="$(printf '%s' "${module_summary}" | jq -r '.present | if length > 0 then join(", ") else "none" end' 2>/dev/null || echo "unknown")"
    missing_modules="$(printf '%s' "${module_summary}" | jq -r '.missing | if length > 0 then join(", ") else "none" end' 2>/dev/null || echo "unknown")"
    echo "[v2k] Initramfs-tools modules present: ${present_modules}"
    echo "[v2k] Initramfs-tools modules missing: ${missing_modules}"
    if [[ "${require_lvm}" -eq 1 ]]; then
      echo "[v2k] Initramfs-tools LVM stack: lvm=${lvm_present}, dm_mod=${dm_present}"
    fi
  fi

  [[ "${summary_failed}" -eq 0 \
    && "${verify_rc}" -eq 0 \
    && "${missing_count}" -eq 0 \
    && ( "${require_lvm}" -eq 0 \
      || ( "${lvm_present}" -eq 1 && "${dm_present}" -eq 1 ) ) ]]
}

v2k_linux_bootstrap_configure_initramfs_tools() {
  local rootmnt="$1"
  local modules_file="${rootmnt}/etc/initramfs-tools/modules"
  local config_file="${rootmnt}/etc/initramfs-tools/conf.d/zz-ablestack-v2k"
  local module=""

  mkdir -p "${rootmnt}/etc/initramfs-tools/conf.d" || return 1
  touch "${modules_file}" || return 1
  for module in virtio_pci virtio_scsi virtio_blk scsi_mod dm_mod; do
    if ! grep -Eq "^[[:space:]]*${module}([[:space:]]|$)" "${modules_file}" 2>/dev/null; then
      printf '%s\n' "${module}" >> "${modules_file}" || return 1
    fi
  done
  cat > "${config_file}" <<'EOF'
# Generated by ABLESTACK V2K. A generic initramfs must not inherit the
# converter host's storage topology.
MODULES=most
EOF
}

v2k_linux_bootstrap_disable_lvm_devices_file() {
  # RHEL/Rocky 9 records hardware-specific device identities in system.devices.
  # A VMware identity cannot be reused after the root PV moves to virtio. Keep a
  # recoverable backup and let LVM use its normal device scan on the target VM.
  # Usage: v2k_linux_bootstrap_disable_lvm_devices_file <rootmnt> <out_backup>
  local rootmnt="$1"
  local out_backup_name="$2"
  local devices_file="${rootmnt}/etc/lvm/devices/system.devices"
  local backup_file=""

  printf -v "${out_backup_name}" '%s' ""
  if [[ ! -e "${devices_file}" && ! -L "${devices_file}" ]]; then
    return 0
  fi

  backup_file="${devices_file}.v2k-backup"
  if [[ -e "${backup_file}" || -L "${backup_file}" ]]; then
    backup_file="${backup_file}-$$-${RANDOM}"
  fi
  if ! mv -- "${devices_file}" "${backup_file}"; then
    v2k_event ERROR "linux_bootstrap" "" "lvm_devices_file_disable_failed" \
      "$(v2k_linux_bootstrap_json \
        --arg path "/etc/lvm/devices/system.devices" \
        '{path:$path,note:"failed to preserve and disable hardware-specific LVM devices file"}')"
    return 1
  fi

  printf -v "${out_backup_name}" '%s' "${backup_file}"
  v2k_event INFO "linux_bootstrap" "" "lvm_devices_file_disabled" \
    "$(v2k_linux_bootstrap_json \
      --arg path "/etc/lvm/devices/system.devices" \
      --arg backup "/etc/lvm/devices/${backup_file##*/}" \
      '{path:$path,backup:$backup,recoverable:true}')"
}

v2k_linux_bootstrap_restore_lvm_devices_file() {
  local rootmnt="$1"
  local backup_file="${2:-}"
  local devices_file="${rootmnt}/etc/lvm/devices/system.devices"

  [[ -n "${backup_file}" ]] || return 0
  if ! mv -f -- "${backup_file}" "${devices_file}"; then
    v2k_event ERROR "linux_bootstrap" "" "lvm_devices_file_restore_failed" \
      "$(v2k_linux_bootstrap_json \
        --arg path "/etc/lvm/devices/system.devices" \
        --arg backup "/etc/lvm/devices/${backup_file##*/}" \
        '{path:$path,backup:$backup}')"
    return 1
  fi
  v2k_event INFO "linux_bootstrap" "" "lvm_devices_file_restored" \
    "$(v2k_linux_bootstrap_json \
      --arg path "/etc/lvm/devices/system.devices" \
      '{path:$path}')"
}

v2k_linux_bootstrap_prepare_module_tree() {
  local rootmnt="$1"
  local kver="$2"
  local module_root="" module_dir=""
  local depmod_output="" depmod_rc=0 validate_output="" validate_rc=0
  local module_file=""

  module_root="$(v2k_linux_bootstrap_module_root "${rootmnt}" 2>/dev/null || true)"
  if [[ -z "${module_root}" ]]; then
    v2k_event ERROR "linux_bootstrap" "" "kernel_module_root_missing" \
      "$(v2k_linux_bootstrap_json \
        --arg path "/usr/lib/modules" \
        '{path:$path,note:"guest module root is missing or resolves outside the mounted guest"}')"
    return 1
  fi
  module_dir="${module_root}/${kver}"
  if [[ ! -d "${module_dir}" ]]; then
    v2k_event ERROR "linux_bootstrap" "" "kernel_module_tree_missing" \
      "$(v2k_linux_bootstrap_json \
        --arg kver "${kver}" \
        --arg path "/lib/modules/${kver}" \
        '{kver:$kver,path:$path}')"
    return 1
  fi

  module_file="$(
    find -L "${module_dir}" -type f \
      \( -name '*.ko' -o -name '*.ko.*' \) -print -quit 2>/dev/null || true
  )"
  if [[ -z "${module_file}" && ! -s "${module_dir}/modules.builtin" ]]; then
    v2k_event ERROR "linux_bootstrap" "" "kernel_module_payload_missing" \
      "$(v2k_linux_bootstrap_json \
        --arg kver "${kver}" \
        --arg path "/lib/modules/${kver}" \
        '{kver:$kver,path:$path,note:"no loadable modules or modules.builtin metadata found"}')"
    return 1
  fi

  if [[ ! -s "${module_dir}/modules.dep" ]]; then
    v2k_event WARN "linux_bootstrap" "" "kernel_modules_dep_missing" \
      "$(v2k_linux_bootstrap_json \
        --arg kver "${kver}" \
        --arg path "/lib/modules/${kver}/modules.dep" \
        '{kver:$kver,path:$path,action:"depmod"}')"
    v2k_linux_bootstrap_run_event "cmd_depmod" depmod_output depmod_rc -- \
      chroot "${rootmnt}" /bin/bash -lc "depmod -a '${kver}'"
    if [[ "${depmod_rc}" -ne 0 || ! -s "${module_dir}/modules.dep" ]]; then
      v2k_event ERROR "linux_bootstrap" "" "kernel_modules_dep_repair_failed" \
        "$(v2k_linux_bootstrap_json \
          --arg kver "${kver}" \
          --argjson rc "${depmod_rc}" \
          --arg output "${depmod_output}" \
          '{kver:$kver,rc:$rc,output:$output}')"
      return 1
    fi
    v2k_event INFO "linux_bootstrap" "" "kernel_modules_dep_repaired" \
      "$(v2k_linux_bootstrap_json --arg kver "${kver}" '{kver:$kver}')"
  fi

  v2k_linux_bootstrap_run_event "cmd_kernel_modules_validate" validate_output validate_rc -- \
    chroot "${rootmnt}" /bin/bash -lc \
      "for mod in virtio_pci virtio_scsi virtio_blk scsi_mod dm_mod; do
         modinfo -k '${kver}' \"\${mod}\" >/dev/null 2>&1 \
           || grep -Eq \"/\${mod//_/-}\\.ko(\\.(gz|xz|zst))?\$|/\${mod}\\.ko(\\.(gz|xz|zst))?\$\" '/lib/modules/${kver}/modules.builtin' 2>/dev/null \
           || exit 1
       done"
  if [[ "${validate_rc}" -ne 0 ]]; then
    v2k_event ERROR "linux_bootstrap" "" "required_kernel_modules_missing" \
      "$(v2k_linux_bootstrap_json \
        --arg kver "${kver}" \
        --argjson rc "${validate_rc}" \
        --arg output "${validate_output}" \
        '{kver:$kver,rc:$rc,output:$output,required:["virtio_pci","virtio_scsi","virtio_blk","scsi_mod","dm_mod"]}')"
    return 1
  fi

  return 0
}

v2k_linux_bootstrap_rebuild_initramfs() {
  local rootmnt="$1"
  local nbd_dev="$2"
  local root_is_lvm="${3:-0}"

  # ------------------------------------------------------------
  # [Modified] bind mounts for chroot with ISOLATION
  # Instead of binding host /dev, we populate a tmpfs with
  # only the necessary nodes + this VM's NBD devices.
  # ------------------------------------------------------------
  mkdir -p "${rootmnt}/dev" "${rootmnt}/proc" "${rootmnt}/sys" "${rootmnt}/run"
  
  # 1. Mount isolated pseudo-filesystems with explicit filesystem types.
  v2k_linux_bootstrap_mount_typed_robust \
    "tmpfs" "tmpfs" "${rootmnt}/dev" "mode=0755,nosuid,noexec" || return 85

  # 2. Copy essentials from host /dev
  local node
  for node in null zero full random urandom tty console ptmx; do
    if [[ -e "/dev/${node}" ]]; then
      cp -a "/dev/${node}" "${rootmnt}/dev/"
    fi
  done

  # 3. Copy specific NBD device nodes (Current VM's disk only)
  if [[ -n "${nbd_dev}" ]]; then
    cp -a "${nbd_dev}"* "${rootmnt}/dev/" 2>/dev/null || true
  fi

  v2k_linux_bootstrap_mount_typed_robust \
    "proc" "proc" "${rootmnt}/proc" "" || return 85
  v2k_linux_bootstrap_mount_typed_robust \
    "sysfs" "sysfs" "${rootmnt}/sys" "" || return 85
  v2k_linux_bootstrap_mount_typed_robust \
    "tmpfs" "tmpfs" "${rootmnt}/run" "mode=0755,nosuid,nodev" || return 85

  # Harden propagation (best-effort)
  mount --make-rslave "${rootmnt}/dev"  >/dev/null 2>&1 || true
  mount --make-rslave "${rootmnt}/proc" >/dev/null 2>&1 || true
  mount --make-rslave "${rootmnt}/sys"  >/dev/null 2>&1 || true
  mount --make-rslave "${rootmnt}/run"  >/dev/null 2>&1 || true

  # Detect distro family and bootloader using broad marker coverage.
  local distro_json os_id os_like os_version_id os_pretty os_source
  local prefer_initramfs_tools=0
  local bootloader_json bootloader bootloader_source
  distro_json="$(v2k_linux_guest_detect_distro "${rootmnt}" 2>/dev/null || echo '{}')"
  os_id="$(printf '%s' "${distro_json}" | jq -r '.id // ""' 2>/dev/null || true)"
  os_like="$(printf '%s' "${distro_json}" | jq -r '.like // ""' 2>/dev/null || true)"
  os_version_id="$(printf '%s' "${distro_json}" | jq -r '.version_id // ""' 2>/dev/null || true)"
  os_pretty="$(printf '%s' "${distro_json}" | jq -r '.pretty_name // ""' 2>/dev/null || true)"
  os_source="$(printf '%s' "${distro_json}" | jq -r '.source // ""' 2>/dev/null || true)"
  if [[ "${os_id}" =~ ^(ubuntu|debian|linuxmint|pop)$ \
      || " ${os_like} " == *" debian "* \
      || " ${os_like} " == *" ubuntu "* ]]; then
    prefer_initramfs_tools=1
  fi

  bootloader_json="$(v2k_linux_guest_detect_bootloader "${rootmnt}" 2>/dev/null || echo '{}')"
  bootloader="$(printf '%s' "${bootloader_json}" | jq -r '.bootloader // "unknown"' 2>/dev/null || true)"
  bootloader_source="$(printf '%s' "${bootloader_json}" | jq -r '.source // ""' 2>/dev/null || true)"

  # Persist virtio module load hints (harmless if already present)
  mkdir -p "${rootmnt}/etc/modules-load.d" "${rootmnt}/etc/dracut.conf.d"
  cat > "${rootmnt}/etc/modules-load.d/ablestack-v2k-virtio.conf" <<'EOF'
virtio_pci
virtio_scsi
virtio_blk
scsi_mod
dm_mod
EOF

  # Build a portable target initramfs. This command runs from a migration
  # chroot, not from the VM that will boot the disk, so host-only discovery
  # would otherwise capture the converter host/NBD topology.
  cat > "${rootmnt}/etc/dracut.conf.d/99-ablestack-v2k-virtio.conf" <<'EOF'
hostonly="no"
lvmconf="no"
add_dracutmodules+=" lvm "
add_drivers+=" virtio_pci virtio_scsi virtio_blk scsi_mod dm_mod "
EOF

  v2k_event INFO "linux_bootstrap" "" "initramfs_rebuild_start" \
    "$(v2k_linux_bootstrap_json \
      --arg id "${os_id}" \
      --arg like "${os_like}" \
      --arg version_id "${os_version_id}" \
      --arg pretty_name "${os_pretty}" \
      --arg identity_source "${os_source}" \
      --arg bootloader "${bootloader}" \
      --arg bootloader_source "${bootloader_source}" \
      '{id:$id,like:$like,version_id:$version_id,pretty_name:$pretty_name,identity_source:$identity_source,bootloader:$bootloader,bootloader_source:$bootloader_source}')"

  # Function for final sync barrier
  flush_buffers() {
      v2k_event INFO "linux_bootstrap" "" "syncing_disks" "{}"
      sync
      if [[ -n "${nbd_dev}" && -b "${nbd_dev}" ]]; then
          blockdev --flushbufs "${nbd_dev}" >/dev/null 2>&1 || true
      fi
  }

  # Choose rebuild tool
  if [[ "${prefer_initramfs_tools}" -eq 0 ]] \
      && chroot "${rootmnt}" /bin/bash -lc 'command -v dracut >/dev/null 2>&1'; then
    # RHEL/Rocky/Alma etc.
    local kernel_selection="" kver="" kver_source=""
    local final_image="" temp_image=""
    local dout="" drc=0 install_out="" install_rc=0
    local candidates_json=""
    local existing_usable=1
    local lvm_devices_file_present=0
    local lvm_devices_backup=""

    kernel_selection="$(v2k_linux_bootstrap_select_kernel "${rootmnt}" 2>/dev/null || true)"
    IFS=$'\t' read -r kver kver_source <<< "${kernel_selection}"
    if [[ -z "${kver}" ]]; then
      candidates_json="$(
        v2k_linux_bootstrap_kernel_candidates "${rootmnt}" \
          | jq -Rsc 'split("\n") | map(select(length > 0))' 2>/dev/null \
          || echo '[]'
      )"
      v2k_event ERROR "linux_bootstrap" "" "kernel_version_not_found" \
        "$(v2k_linux_bootstrap_json \
          --argjson candidates "${candidates_json}" \
          '{note:"no bootable kernel candidate found",candidates:$candidates}')"
      return 82
    fi
    v2k_event INFO "linux_bootstrap" "" "kernel_version_selected" \
      "$(v2k_linux_bootstrap_json \
        --arg kver "${kver}" \
        --arg source "${kver_source}" \
        '{kver:$kver,source:$source}')"

    if [[ "${root_is_lvm}" -eq 1 \
        && ( -e "${rootmnt}/etc/lvm/devices/system.devices" \
          || -L "${rootmnt}/etc/lvm/devices/system.devices" ) ]]; then
      lvm_devices_file_present=1
      v2k_event WARN "linux_bootstrap" "" "lvm_devices_file_migration_required" \
        "$(v2k_linux_bootstrap_json \
          --arg path "/etc/lvm/devices/system.devices" \
          '{path:$path,note:"hardware-specific LVM device identities must not be reused after VMware-to-virtio migration"}')"
    fi

    final_image="/boot/initramfs-${kver}.img"
    if [[ -s "${rootmnt}${final_image}" ]]; then
      existing_usable=1
      if ! v2k_linux_bootstrap_verify_initramfs_virtio \
          "${rootmnt}" "${kver}" "${final_image}" "verify_existing_initramfs_virtio"; then
        existing_usable=0
      fi
      if [[ "${root_is_lvm}" -eq 1 ]] \
          && ! v2k_linux_bootstrap_verify_initramfs_lvm \
            "${rootmnt}" "${kver}" "${final_image}" "verify_existing_initramfs_lvm"; then
        existing_usable=0
      fi
      if [[ "${lvm_devices_file_present}" -eq 1 ]]; then
        existing_usable=0
      fi
      if [[ "${existing_usable}" -eq 1 ]]; then
        v2k_event INFO "linux_bootstrap" "" "initramfs_existing_usable" \
          "$(v2k_linux_bootstrap_json \
            --arg kver "${kver}" \
            --arg image "${final_image}" \
            --argjson root_is_lvm "${root_is_lvm}" \
            '{kver:$kver,image:$image,root_is_lvm:$root_is_lvm,rebuild:false}')"
        return 0
      fi
      v2k_event WARN "linux_bootstrap" "" "initramfs_existing_not_portable" \
        "$(v2k_linux_bootstrap_json \
          --arg kver "${kver}" \
          --arg image "${final_image}" \
          --argjson root_is_lvm "${root_is_lvm}" \
          --argjson lvm_devices_file_present "${lvm_devices_file_present}" \
          '{kver:$kver,image:$image,root_is_lvm:$root_is_lvm,lvm_devices_file_present:$lvm_devices_file_present,action:"rebuild"}')"
    fi

    if ! v2k_linux_bootstrap_prepare_module_tree "${rootmnt}" "${kver}"; then
      v2k_event ERROR "linux_bootstrap" "" "kernel_module_tree_invalid" \
        "$(v2k_linux_bootstrap_json \
          --arg kver "${kver}" \
          '{kver:$kver,note:"module tree cannot safely rebuild initramfs"}')"
      return 82
    fi

    if [[ "${root_is_lvm}" -eq 1 ]] \
        && ! v2k_linux_bootstrap_disable_lvm_devices_file \
          "${rootmnt}" lvm_devices_backup; then
      return 82
    fi

    temp_image="/boot/.initramfs-${kver}.v2k-$$-${RANDOM}.img"
    rm -f -- "${rootmnt}${temp_image}"
    v2k_linux_bootstrap_run_event "cmd_dracut" dout drc -- \
      chroot "${rootmnt}" /usr/bin/env -u LVM_SYSTEM_DIR /bin/bash -lc \
        "dracut -f -v --no-hostonly --fstab --add 'lvm' --add-drivers 'virtio_pci virtio_scsi virtio_blk scsi_mod dm_mod' --kver '${kver}' '${temp_image}'"
    if [[ "${drc}" -ne 0 ]]; then
      rm -f -- "${rootmnt}${temp_image}"
      v2k_linux_bootstrap_restore_lvm_devices_file \
        "${rootmnt}" "${lvm_devices_backup}" || true
      v2k_event ERROR "linux_bootstrap" "" "dracut_failed" \
        "$(v2k_linux_bootstrap_json \
          --arg kver "${kver}" \
          --arg image "${temp_image}" \
          --argjson rc "${drc}" \
          --arg output "${dout}" \
          '{kver:$kver,image:$image,rc:$rc,output:$output}')"
      return 82
    fi

    if ! v2k_linux_bootstrap_verify_initramfs_virtio \
        "${rootmnt}" "${kver}" "${temp_image}" "verify_staged_initramfs_virtio"; then
      rm -f -- "${rootmnt}${temp_image}"
      v2k_linux_bootstrap_restore_lvm_devices_file \
        "${rootmnt}" "${lvm_devices_backup}" || true
      v2k_event ERROR "linux_bootstrap" "" "initramfs_verify_failed" \
        "$(v2k_linux_bootstrap_json \
          --arg kver "${kver}" \
          --arg image "${temp_image}" \
          '{kver:$kver,image:$image,note:"all required virtio drivers were not found in staged initramfs"}')"
      return 82
    fi

    if [[ "${root_is_lvm}" -eq 1 ]] \
        && ! v2k_linux_bootstrap_verify_initramfs_lvm \
          "${rootmnt}" "${kver}" "${temp_image}" "verify_staged_initramfs_lvm"; then
      rm -f -- "${rootmnt}${temp_image}"
      v2k_linux_bootstrap_restore_lvm_devices_file \
        "${rootmnt}" "${lvm_devices_backup}" || true
      v2k_event ERROR "linux_bootstrap" "" "initramfs_lvm_verify_failed" \
        "$(v2k_linux_bootstrap_json \
          --arg kver "${kver}" \
          --arg image "${temp_image}" \
          '{kver:$kver,image:$image,note:"LVM and device-mapper boot stack was not found in staged initramfs"}')"
      return 82
    fi

    # Flush the validated staged image before the atomic rename. The existing
    # initramfs remains untouched until this point.
    flush_buffers

    v2k_linux_bootstrap_run_event "cmd_initramfs_install" install_out install_rc -- \
      mv -f -- "${rootmnt}${temp_image}" "${rootmnt}${final_image}"
    if [[ "${install_rc}" -ne 0 ]]; then
      rm -f -- "${rootmnt}${temp_image}"
      v2k_linux_bootstrap_restore_lvm_devices_file \
        "${rootmnt}" "${lvm_devices_backup}" || true
      v2k_event ERROR "linux_bootstrap" "" "initramfs_install_failed" \
        "$(v2k_linux_bootstrap_json \
          --arg kver "${kver}" \
          --arg image "${final_image}" \
          --argjson rc "${install_rc}" \
          --arg output "${install_out}" \
          '{kver:$kver,image:$image,rc:$rc,output:$output}')"
      return 82
    fi
    flush_buffers

    if [[ -n "${lvm_devices_backup}" ]]; then
      v2k_event INFO "linux_bootstrap" "" "lvm_devices_file_backup_retained" \
        "$(v2k_linux_bootstrap_json \
          --arg backup "/etc/lvm/devices/${lvm_devices_backup##*/}" \
          '{backup:$backup,note:"original VMware device identities preserved for manual recovery"}')"
    fi

    v2k_event INFO "linux_bootstrap" "" "dracut_ok" \
      "$(v2k_linux_bootstrap_json \
        --arg kver "${kver}" \
        --arg image "${final_image}" \
        --arg source "${kver_source}" \
        --argjson root_is_lvm "${root_is_lvm}" \
        '{kver:$kver,image:$image,kernel_source:$source,root_is_lvm:$root_is_lvm,hostonly:false,atomic_install:true}')"
    return 0
  fi

  if chroot "${rootmnt}" /bin/bash -lc \
      'command -v update-initramfs >/dev/null 2>&1'; then
    # Debian/Ubuntu: build one staged image with mkinitramfs instead of
    # allowing update-initramfs -u -k all to overwrite active images in place.
    local ubuntu_tools_out="" ubuntu_tools_rc=0
    local kernel_selection="" kver="" kver_source=""
    local final_image="" temp_image="" backup_image=""
    local build_out="" build_rc=0 backup_out="" backup_rc=0
    local install_out="" install_rc=0

    v2k_linux_bootstrap_run_event \
      "cmd_initramfs_tools_validate" ubuntu_tools_out ubuntu_tools_rc -- \
      chroot "${rootmnt}" /bin/bash -lc \
        'command -v mkinitramfs >/dev/null 2>&1 && command -v lsinitramfs >/dev/null 2>&1'
    if [[ "${ubuntu_tools_rc}" -ne 0 ]]; then
      v2k_event ERROR "linux_bootstrap" "" "initramfs_tools_incomplete" \
        "$(v2k_linux_bootstrap_json \
          --argjson rc "${ubuntu_tools_rc}" \
          --arg output "${ubuntu_tools_out}" \
          '{rc:$rc,output:$output,required:["update-initramfs","mkinitramfs","lsinitramfs"]}')"
      return 83
    fi

    kernel_selection="$(v2k_linux_bootstrap_select_kernel "${rootmnt}" 2>/dev/null || true)"
    IFS=$'\t' read -r kver kver_source <<< "${kernel_selection}"
    if [[ -z "${kver}" ]]; then
      v2k_event ERROR "linux_bootstrap" "" "initramfs_tools_kernel_not_found" \
        '{"note":"no bootable Debian/Ubuntu kernel candidate found"}'
      return 83
    fi
    v2k_event INFO "linux_bootstrap" "" "initramfs_tools_kernel_selected" \
      "$(v2k_linux_bootstrap_json \
        --arg kver "${kver}" \
        --arg source "${kver_source}" \
        '{kver:$kver,source:$source}')"

    if ! v2k_linux_bootstrap_configure_initramfs_tools "${rootmnt}"; then
      v2k_event ERROR "linux_bootstrap" "" "initramfs_tools_config_failed" \
        '{"note":"failed to persist portable initramfs-tools module configuration"}'
      return 83
    fi

    if [[ -e "${rootmnt}/boot/initrd.img-${kver}" \
        || -L "${rootmnt}/boot/initrd.img-${kver}" ]]; then
      final_image="/boot/initrd.img-${kver}"
    elif [[ -e "${rootmnt}/boot/initramfs-${kver}.img" \
        || -L "${rootmnt}/boot/initramfs-${kver}.img" ]]; then
      final_image="/boot/initramfs-${kver}.img"
    else
      final_image="/boot/initrd.img-${kver}"
    fi

    if [[ -s "${rootmnt}${final_image}" ]] \
        && v2k_linux_bootstrap_verify_initramfs_tools \
          "${rootmnt}" "${kver}" "${final_image}" \
          "verify_existing_initramfs_tools" "${root_is_lvm}"; then
      v2k_event INFO "linux_bootstrap" "" "initramfs_tools_existing_usable" \
        "$(v2k_linux_bootstrap_json \
          --arg kver "${kver}" \
          --arg image "${final_image}" \
          --argjson root_is_lvm "${root_is_lvm}" \
          '{kver:$kver,image:$image,root_is_lvm:$root_is_lvm,rebuild:false}')"
      return 0
    fi

    if ! v2k_linux_bootstrap_prepare_module_tree "${rootmnt}" "${kver}"; then
      v2k_event ERROR "linux_bootstrap" "" "initramfs_tools_module_tree_invalid" \
        "$(v2k_linux_bootstrap_json \
          --arg kver "${kver}" \
          '{kver:$kver,note:"module tree cannot safely build a staged initramfs"}')"
      return 83
    fi

    temp_image="/boot/.initrd.img-${kver}.v2k-$$-${RANDOM}"
    rm -f -- "${rootmnt}${temp_image}"
    v2k_linux_bootstrap_run_event "cmd_mkinitramfs" build_out build_rc -- \
      chroot "${rootmnt}" /usr/bin/env -u LVM_SYSTEM_DIR /bin/bash -lc \
        "mkinitramfs -o '${temp_image}' '${kver}'"
    if [[ "${build_rc}" -ne 0 || ! -s "${rootmnt}${temp_image}" ]]; then
      rm -f -- "${rootmnt}${temp_image}"
      v2k_event ERROR "linux_bootstrap" "" "mkinitramfs_failed" \
        "$(v2k_linux_bootstrap_json \
          --arg kver "${kver}" \
          --arg image "${temp_image}" \
          --argjson rc "${build_rc}" \
          --arg output "${build_out}" \
          '{kver:$kver,image:$image,rc:$rc,output:$output}')"
      return 83
    fi

    if ! v2k_linux_bootstrap_verify_initramfs_tools \
        "${rootmnt}" "${kver}" "${temp_image}" \
        "verify_staged_initramfs_tools" "${root_is_lvm}"; then
      rm -f -- "${rootmnt}${temp_image}"
      v2k_event ERROR "linux_bootstrap" "" "initramfs_tools_verify_failed" \
        "$(v2k_linux_bootstrap_json \
          --arg kver "${kver}" \
          --arg image "${temp_image}" \
          --argjson root_is_lvm "${root_is_lvm}" \
          '{kver:$kver,image:$image,root_is_lvm:$root_is_lvm,note:"required target boot modules were not found in staged initramfs"}')"
      return 83
    fi

    flush_buffers

    if [[ -e "${rootmnt}${final_image}" || -L "${rootmnt}${final_image}" ]]; then
      backup_image="${final_image}.v2k-backup"
      if [[ -e "${rootmnt}${backup_image}" || -L "${rootmnt}${backup_image}" ]]; then
        backup_image="${backup_image}-$$-${RANDOM}"
      fi
      v2k_linux_bootstrap_run_event \
        "cmd_initramfs_tools_backup" backup_out backup_rc -- \
        cp -a -- "${rootmnt}${final_image}" "${rootmnt}${backup_image}"
      if [[ "${backup_rc}" -ne 0 || ! -s "${rootmnt}${backup_image}" ]]; then
        rm -f -- "${rootmnt}${temp_image}" "${rootmnt}${backup_image}"
        v2k_event ERROR "linux_bootstrap" "" "initramfs_tools_backup_failed" \
          "$(v2k_linux_bootstrap_json \
            --arg kver "${kver}" \
            --arg image "${final_image}" \
            --arg backup "${backup_image}" \
            --argjson rc "${backup_rc}" \
            --arg output "${backup_out}" \
            '{kver:$kver,image:$image,backup:$backup,rc:$rc,output:$output}')"
        return 83
      fi
    fi

    v2k_linux_bootstrap_run_event \
      "cmd_initramfs_tools_install" install_out install_rc -- \
      mv -f -- "${rootmnt}${temp_image}" "${rootmnt}${final_image}"
    if [[ "${install_rc}" -ne 0 ]]; then
      rm -f -- "${rootmnt}${temp_image}"
      v2k_event ERROR "linux_bootstrap" "" "initramfs_tools_install_failed" \
        "$(v2k_linux_bootstrap_json \
          --arg kver "${kver}" \
          --arg image "${final_image}" \
          --arg backup "${backup_image}" \
          --argjson rc "${install_rc}" \
          --arg output "${install_out}" \
          '{kver:$kver,image:$image,backup:$backup,rc:$rc,output:$output}')"
      return 83
    fi

    flush_buffers
    v2k_event INFO "linux_bootstrap" "" "initramfs_tools_ok" \
      "$(v2k_linux_bootstrap_json \
        --arg kver "${kver}" \
        --arg image "${final_image}" \
        --arg backup "${backup_image}" \
        --arg source "${kver_source}" \
        --argjson root_is_lvm "${root_is_lvm}" \
        '{kver:$kver,image:$image,backup:(if $backup == "" then null else $backup end),kernel_source:$source,root_is_lvm:$root_is_lvm,atomic_install:true}')"
    return 0
  fi

  v2k_event ERROR "linux_bootstrap" "" "no_initramfs_tool" \
    "{\"note\":\"dracut or complete initramfs-tools stack not found in guest\"}"
  return 84
}

v2k_set_paths() {
  local workdir_in="${1:-}"
  local run_id_in="${2:-}"
  local manifest_in="${3:-}"
  local log_in="${4:-}"

  # ------------------------------------------------------------
  # Apply defaults as documented in ablestack_v2k usage:
  #   --manifest default: <workdir>/manifest.json
  #   --log      default: <workdir>/events.log
  #
  # Also support:
  #   If only --manifest is given, infer workdir = dirname(manifest)
  #
  # IMPORTANT:
  #   Do NOT auto-generate workdir when empty here.
  #   init command already generates workdir/run-id/manifest/log.
  # ------------------------------------------------------------

  # Normalize empty/"null"
  if [[ "${workdir_in}" == "null" ]]; then workdir_in=""; fi
  if [[ "${manifest_in}" == "null" ]]; then manifest_in=""; fi
  if [[ "${log_in}" == "null" ]]; then log_in=""; fi

  # If manifest is provided but workdir is not, infer workdir.
  if [[ -z "${workdir_in}" && -n "${manifest_in}" ]]; then
    workdir_in="$(dirname "${manifest_in}")"
  fi

  # If workdir is provided, default manifest/log under it.
  if [[ -n "${workdir_in}" ]]; then
    # trim trailing slashes
    workdir_in="${workdir_in%/}"
    if [[ -z "${manifest_in}" ]]; then
      manifest_in="${workdir_in}/manifest.json"
    fi
    if [[ -z "${log_in}" ]]; then
      log_in="${workdir_in}/events.log"
    fi
  fi

  export V2K_WORKDIR="${workdir_in}"
  export V2K_RUN_ID="${run_id_in}"
  export V2K_MANIFEST="${manifest_in}"
  export V2K_EVENTS_LOG="${log_in}"

}

# ------------------------------------------------------------
# ABLESTACK Host defaults (fixed paths)
# - VirtIO ISO is already installed on ABLESTACK hosts.
# - WinPE ISO is shipped/installed with ablestack_v2k package.
#   (Both can be overridden by CLI options or env.)
# ------------------------------------------------------------

v2k_resolve_virtio_iso() {
  # Echo resolved path or empty.
  local p="${1-}"
  if [[ -n "${p}" ]]; then
    if [[ -f "${p}" && -r "${p}" && -s "${p}" ]]; then
      readlink -e -- "${p}"
      return 0
    fi
    echo "[v2k] Explicit VirtIO ISO is not a readable non-empty file: ${p}" >&2
    return 1
  fi

  if [[ -n "${V2K_VIRTIO_ISO-}" ]]; then
    if [[ -f "${V2K_VIRTIO_ISO}" && -r "${V2K_VIRTIO_ISO}" && -s "${V2K_VIRTIO_ISO}" ]]; then
      readlink -e -- "${V2K_VIRTIO_ISO}"
      return 0
    fi
    echo "[v2k] V2K_VIRTIO_ISO is set but is not a readable non-empty file: ${V2K_VIRTIO_ISO}" >&2
    return 1
  fi

  local virtio_root="${V2K_VIRTIO_INSTALL_ROOT:-/usr/share/virtio-win}"
  local candidates=(
    "${virtio_root}/virtio-win.iso"
    "${virtio_root}/virtio-win-*.iso"
    "${virtio_root}/*.iso"
    "/usr/share/virtio-win.iso"
  )
  local c f
  for c in "${candidates[@]}"; do
    # shellcheck disable=SC2086
    for f in ${c}; do
      [[ -f "${f}" && -r "${f}" && -s "${f}" ]] || continue
      readlink -e -- "${f}"
      return 0
    done
  done
  return 1
}

v2k_resolve_winpe_iso() {
  # Echo one verified absolute path. Explicit CLI/environment overrides are
  # strict. Automatic resolution uses RPM metadata first, then the compatibility
  # link, and finally one unambiguous legacy payload.
  local p="${1-}"
  local install_root="${V2K_WINPE_INSTALL_ROOT:-/usr/share/ablestack/v2k}"
  local payload_root="${install_root}/winpe"
  local metadata="${payload_root}/current.json"
  local compatibility_link="${install_root}/winpe.iso"
  local filename="" expected_sha="" actual_sha="" candidate=""
  local -a discovered=()

  if [[ -n "${p}" ]]; then
    if [[ -f "${p}" && -r "${p}" && -s "${p}" ]]; then
      readlink -e -- "${p}"
      return 0
    fi
    echo "[v2k] Explicit WinPE ISO is not a readable non-empty file: ${p}" >&2
    return 1
  fi

  if [[ -n "${V2K_WINPE_ISO-}" ]]; then
    if [[ -f "${V2K_WINPE_ISO}" && -r "${V2K_WINPE_ISO}" && -s "${V2K_WINPE_ISO}" ]]; then
      readlink -e -- "${V2K_WINPE_ISO}"
      return 0
    fi
    echo "[v2k] V2K_WINPE_ISO is set but is not a readable non-empty file: ${V2K_WINPE_ISO}" >&2
    return 1
  fi

  if [[ -s "${metadata}" ]]; then
    filename="$(jq -r '.filename // empty' "${metadata}" 2>/dev/null || true)"
    expected_sha="$(jq -r '.sha256 // empty' "${metadata}" 2>/dev/null || true)"
    if [[ -z "${filename}" || "${filename}" == */* || "${filename}" == "." || "${filename}" == ".." ]]; then
      echo "[v2k] Invalid WinPE RPM metadata filename: ${metadata}" >&2
      return 1
    fi
    if [[ ! "${expected_sha}" =~ ^[0-9a-fA-F]{64}$ ]]; then
      echo "[v2k] Invalid WinPE RPM metadata checksum: ${metadata}" >&2
      return 1
    fi

    candidate="${payload_root}/${filename}"
    if [[ ! -f "${candidate}" || ! -r "${candidate}" || ! -s "${candidate}" ]]; then
      echo "[v2k] WinPE RPM metadata target is missing or unreadable: ${candidate}" >&2
      return 1
    fi
    actual_sha="$(sha256sum -- "${candidate}" | awk '{print $1}')"
    if [[ "${actual_sha,,}" != "${expected_sha,,}" ]]; then
      echo "[v2k] WinPE RPM metadata checksum mismatch: ${candidate}" >&2
      return 1
    fi

    if [[ ! -f "${compatibility_link}" ]] \
        || [[ "$(readlink -e -- "${compatibility_link}" 2>/dev/null || true)" \
          != "$(readlink -e -- "${candidate}")" ]]; then
      echo "[v2k] WARN: WinPE compatibility link is missing or stale; using verified RPM metadata target: ${candidate}" >&2
    fi
    readlink -e -- "${candidate}"
    return 0
  fi

  if [[ -d "${payload_root}" ]]; then
    mapfile -d '' -t discovered < <(
      find "${payload_root}" -maxdepth 1 -type f -name '*.iso' -print0 2>/dev/null \
        | LC_ALL=C sort -z
    )
  fi
  if [[ "${#discovered[@]}" -gt 1 ]]; then
    echo "[v2k] Multiple WinPE ISO candidates found without authoritative metadata:" >&2
    printf '  %s\n' "${discovered[@]}" >&2
    return 1
  fi
  if [[ "${#discovered[@]}" -eq 1 ]]; then
    candidate="${discovered[0]}"
    if [[ -r "${candidate}" && -s "${candidate}" ]]; then
      if [[ ! -f "${compatibility_link}" ]] \
          || [[ "$(readlink -e -- "${compatibility_link}" 2>/dev/null || true)" \
            != "$(readlink -e -- "${candidate}")" ]]; then
        echo "[v2k] WARN: WinPE compatibility link is missing or stale; using the only installed ISO: ${candidate}" >&2
      fi
      readlink -e -- "${candidate}"
      return 0
    fi
  fi

  if [[ -f "${compatibility_link}" && -r "${compatibility_link}" && -s "${compatibility_link}" ]]; then
    readlink -e -- "${compatibility_link}"
    return 0
  fi

  discovered=()
  if [[ -d "${install_root}" ]]; then
    mapfile -d '' -t discovered < <(
      find "${install_root}" -maxdepth 1 -type f -name '*.iso' -print0 2>/dev/null \
        | LC_ALL=C sort -z
    )
  fi

  if [[ "${#discovered[@]}" -eq 1 ]]; then
    candidate="${discovered[0]}"
    if [[ -r "${candidate}" && -s "${candidate}" ]]; then
      echo "[v2k] WARN: WinPE RPM metadata/link unavailable; using the only top-level ISO: ${candidate}" >&2
      readlink -e -- "${candidate}"
      return 0
    fi
  elif [[ "${#discovered[@]}" -gt 1 ]]; then
    echo "[v2k] Multiple WinPE ISO candidates found without authoritative metadata:" >&2
    printf '  %s\n' "${discovered[@]}" >&2
    return 1
  fi

  echo "[v2k] No usable WinPE ISO found under ${install_root}" >&2
  return 1
}

v2k_verify_preflight_iso_unchanged() {
  local label="$1"
  local path="$2"
  local expected_path="$3"
  local expected_sha="$4"
  local resolved="" actual_sha=""

  if [[ ! -f "${path}" || ! -r "${path}" || ! -s "${path}" ]]; then
    echo "[v2k] ${label} ISO disappeared after cutover preflight: ${path}" >&2
    return 1
  fi
  resolved="$(readlink -e -- "${path}" 2>/dev/null || true)"
  if [[ -z "${resolved}" || "${resolved}" != "${expected_path}" ]]; then
    echo "[v2k] ${label} ISO path changed after cutover preflight: ${path}" >&2
    return 1
  fi
  actual_sha="$(sha256sum -- "${resolved}" | awk '{print $1}')"
  if [[ -z "${actual_sha}" || "${actual_sha,,}" != "${expected_sha,,}" ]]; then
    echo "[v2k] ${label} ISO checksum changed after cutover preflight: ${resolved}" >&2
    return 1
  fi
}

# Compute the SSL SHA1 thumbprint for vCenter or another target server.
v2k_get_ssl_thumbprint_sha1() {
  local host="$1"
  [[ -n "${host}" ]] || return 1
  echo | openssl s_client -connect "${host}:443" 2>/dev/null \
    | openssl x509 -noout -fingerprint -sha1 \
    | cut -d= -f2 | tr '[:lower:]' '[:upper:]'
}

v2k_require_manifest() {
  if [[ -z "${V2K_MANIFEST:-}" ]]; then
    echo "Manifest path not set" >&2
    exit 2
  fi
  if [[ ! -f "${V2K_MANIFEST}" ]]; then
    echo "Manifest not found: ${V2K_MANIFEST}" >&2
    exit 2
  fi
}

v2k_manifest_append_sync_issue() {
  # Append a runtime sync-issue record into manifest for status observability.
  # This is intentionally engine-owned so status can surface "incr aborted but cutover continued".
  #
  # Usage: v2k_manifest_append_sync_issue <which> <code:int> <reason> <details_json>
  local which="${1:-}"
  local code="${2:-0}"
  local reason="${3:-}"
  local details_json="${4-}"

  v2k_require_manifest

  [[ -n "${details_json}" ]] || details_json='{}'
  local ts
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  # ensure details_json is valid json object; if not, fallback {}
  if ! printf '%s' "${details_json}" | jq -e '.' >/dev/null 2>&1; then
    details_json="{}"
  fi

  local tmp
  tmp="$(mktemp "${V2K_WORKDIR:-/tmp}/manifest.json.XXXXXX" 2>/dev/null || mktemp "/tmp/manifest.json.XXXXXX")"
  chmod 600 "${tmp}" 2>/dev/null || true

  # Append to .runtime.sync_issues (create array if missing)
  if ! jq --arg which "${which}" \
        --arg ts "${ts}" \
        --argjson code "${code}" \
        --arg reason "${reason}" \
        --argjson details "${details_json}" \
        '
        .runtime = (.runtime // {}) |
        .runtime.sync_issues = (.runtime.sync_issues // []) |
        .runtime.sync_issues += [{
          "which": $which,
          "code": $code,
          "reason": $reason,
          "ts": $ts,
          "details": $details
        }]
        ' "${V2K_MANIFEST}" > "${tmp}"; then
    rm -f "${tmp}" 2>/dev/null || true
    return 1
  fi
  mv -f "${tmp}" "${V2K_MANIFEST}"
}

v2k_now_ms() {
  # returns epoch milliseconds if possible, else seconds*1000
  local ms=""
  ms="$(date +%s%3N 2>/dev/null || true)"
  if [[ -n "${ms}" && "${ms}" =~ ^[0-9]+$ ]]; then
    echo "${ms}"
    return 0
  fi
  local s
  s="$(date +%s 2>/dev/null || echo 0)"
  echo $((s * 1000))
}

v2k_json_ensure_object() {
  # Normalize possibly-empty / invalid JSON into a valid JSON object string.
  # - empty/null -> {}
  # - valid json but not object -> {}
  # - invalid json -> {}
  local s="${1:-}"
  if [[ -z "${s}" || "${s}" == "null" ]]; then
    printf '%s' "{}"
    return 0
  fi
  if printf '%s' "${s}" | jq -e 'type=="object"' >/dev/null 2>&1; then
    printf '%s' "${s}"
    return 0
  fi
  printf '%s' "{}"
}

v2k_step_start() {
  # Usage: v2k_step_start <phase> <step> <json>
  local phase="$1" step="$2" payload="${3:-{}}"
  v2k_event INFO "${phase}" "" "${step}_start" "${payload}"
}

v2k_step_done() {
  # Usage: v2k_step_done <phase> <step> <start_ms> <rc> <json_extra>
  local phase="$1" step="$2" start_ms="$3" rc="$4" extra="${5:-{}}"
  extra="$(v2k_json_ensure_object "${extra}")"
  local end_ms dur
  end_ms="$(v2k_now_ms)"
  if [[ -n "${start_ms}" && "${start_ms}" =~ ^[0-9]+$ && -n "${end_ms}" && "${end_ms}" =~ ^[0-9]+$ ]]; then
    dur=$((end_ms - start_ms))
  else
    dur=-1
  fi
  # merge payload: {rc, elapsed_ms} + extra
  v2k_event INFO "${phase}" "" "${step}_done" \
    "$(jq -nc --argjson rc "${rc}" --argjson elapsed_ms "${dur}" --argjson extra "${extra}" \
      '$extra + {rc:$rc,elapsed_ms:$elapsed_ms}')"
}

v2k_step_fail() {
  # Usage: v2k_step_fail <phase> <step> <start_ms> <rc> <json_extra>
  local phase="$1" step="$2" start_ms="$3" rc="$4" extra="${5:-{}}"
  extra="$(v2k_json_ensure_object "${extra}")"
  local end_ms dur
  end_ms="$(v2k_now_ms)"
  if [[ -n "${start_ms}" && "${start_ms}" =~ ^[0-9]+$ && -n "${end_ms}" && "${end_ms}" =~ ^[0-9]+$ ]]; then
    dur=$((end_ms - start_ms))
  else
    dur=-1
  fi
  v2k_event ERROR "${phase}" "" "${step}_failed" \
    "$(jq -nc --argjson rc "${rc}" --argjson elapsed_ms "${dur}" --argjson extra "${extra}" \
      '$extra + {rc:$rc,elapsed_ms:$elapsed_ms}')"
}

v2k_load_runtime_flags_from_manifest() {
  # The manifest is guaranteed to exist here because v2k_require_manifest already ran.
  local force
  force="$(jq -r '.target.storage.force_block_device // false' "${V2K_MANIFEST}" 2>/dev/null || echo "false")"

  if [[ "${force}" == "true" ]]; then
    export V2K_FORCE_BLOCK_DEVICE="1"
  else
    export V2K_FORCE_BLOCK_DEVICE="0"
  fi

  # Observability: record the force-block-device state as an event.
  # This is emitted outside individual command handlers to avoid phase_start ordering issues.
  v2k_event INFO "runtime" "" "force_block_device" \
    "{\"enabled\":${force},\"source\":\"manifest\",\"manifest\":\"${V2K_MANIFEST}\"}"
}

v2k_restore_runtime_env_from_workdir() {
  local workdir=""
  local govc_env=""
  local vddk_cred=""

  if [[ -n "${V2K_WORKDIR:-}" && -d "${V2K_WORKDIR}" ]]; then
    workdir="${V2K_WORKDIR}"
  elif [[ -n "${V2K_MANIFEST:-}" ]]; then
    workdir="$(dirname "${V2K_MANIFEST}")"
  fi

  [[ -n "${workdir}" && -d "${workdir}" ]] || return 0

  govc_env="${workdir}/govc.env"
  if [[ -f "${govc_env}" ]]; then
    v2k_source_kv_env "${govc_env}" || true
    export GOVC_URL GOVC_USERNAME GOVC_PASSWORD GOVC_INSECURE
  fi

  vddk_cred="${workdir}/vddk.cred"
  if [[ -f "${vddk_cred}" ]]; then
    export V2K_VDDK_CRED_FILE="${vddk_cred}"
    set +u
    # shellcheck disable=SC1090
    source "${vddk_cred}" || true
    set -u
    if [[ -n "${VDDK_USER-}" ]]; then
      export V2K_VDDK_USER="${VDDK_USER}"
    fi
    if [[ -n "${VDDK_SERVER-}" ]]; then
      export V2K_VDDK_SERVER="${VDDK_SERVER}"
    fi
    if [[ -n "${VDDK_THUMBPRINT-}" ]]; then
      export V2K_VDDK_THUMBPRINT="${VDDK_THUMBPRINT}"
    fi
  fi

  return 0
}

v2k_cmd_init() {
  local vm="" vcenter="" dst="" mode="govc" cred_file=""

  # New: VDDK(ESXi) auth (separated from GOVC/vCenter)
  local vddk_cred_file=""
  local compat_profile="${V2K_COMPAT_PROFILE:-auto}"

  # New: target override options (CLI -> env)
  local target_format="" target_storage="" target_map_json=""
  local cloud_allocation_copy=0
  local target_preallocation="" target_preallocation_set=0
  local target_provider="libvirt"
  local cloud_endpoint="" cloud_api_key="" cloud_secret_key="" cloud_cred_file=""
  local cloud_zone_id="" cloud_service_offering_id="" cloud_network_ids="" cloud_storage_id=""
  local cloud_disk_offering_id="" cloud_host_id="" cloud_account="" cloud_domain_id="" cloud_project_id=""
  local cloud_name="" cloud_display_name="" cloud_cpu_speed=""
  local force_block_device=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --vm) vm="${2:-}"; shift 2;;
      --vcenter) vcenter="${2:-}"; shift 2;;
      --dst) dst="${2:-}"; shift 2;;
      --mode) mode="${2:-}"; shift 2;;
      --cred-file) cred_file="${2:-}"; shift 2;;
      --vddk-cred-file) vddk_cred_file="${2:-}"; shift 2;;
      --compat-profile) compat_profile="${2:-}"; shift 2;;

      # --- new options ---
      --target-disk-cache) migration_disk_cache_enum "${2:-}" || return $?; export V2K_TARGET_DISK_CACHE="$2"; shift 2;;
      --guest-config-policy) v2k_guest_config_policy "${2:-}" || return $?; export V2K_GUEST_CONFIG_POLICY="$2"; shift 2;;
      --guest-config-map-json) export V2K_GUEST_CONFIG_MAP_JSON="${2:-}"; shift 2;;
      --guest-config-timeout) v2k_guest_config_timeout_validate "${2:-}" || return $?; export V2K_GUEST_CONFIG_TIMEOUT="$2"; shift 2;;
      --source-guest-user) export V2K_SOURCE_GUEST_USER="${2:-}"; shift 2;;
      --source-guest-password-fd) [[ "${2:-}" =~ ^[0-9]+$ ]] || return 44; export V2K_SOURCE_GUEST_PASSWORD_FD="$2"; shift 2;;
      --root-disk-id) export V2K_ROOT_DISK_ID="${2:-}"; shift 2;;
      --target-disk-controller) v2k_controller_policy_enum "${2:-}" || return $?; export V2K_TARGET_DISK_CONTROLLER="$2"; shift 2;;
      --cloud-allocation-copy) cloud_allocation_copy=1; shift ;;
      --target-preallocation)
        image_preallocation_enum "${2-}" || return $?
        target_preallocation="$2"; target_preallocation_set=1; shift 2 ;;
      --target-format) target_format="${2:-}"; shift 2;;
      --target-storage) target_storage="${2:-}"; shift 2;;
      --target-map-json) target_map_json="${2:-}"; shift 2;;
      --target-provider) target_provider="${2:-}"; shift 2;;
      --cloud-endpoint) cloud_endpoint="${2:-}"; shift 2;;
      --cloud-api-key) cloud_api_key="${2:-}"; shift 2;;
      --cloud-secret-key) cloud_secret_key="${2:-}"; shift 2;;
      --cloud-cred-file) cloud_cred_file="${2:-}"; shift 2;;
      --cloud-zone-id) cloud_zone_id="${2:-}"; shift 2;;
      --cloud-service-offering-id) cloud_service_offering_id="${2:-}"; shift 2;;
      --cloud-network-id)
        cloud_network_ids="${cloud_network_ids:+${cloud_network_ids},}${2:-}"
        shift 2
        ;;
      --cloud-network-ids) cloud_network_ids="${2:-}"; shift 2;;
      --cloud-storage-id) cloud_storage_id="${2:-}"; shift 2;;
      --cloud-disk-offering-id) cloud_disk_offering_id="${2:-}"; shift 2;;
      --cloud-host-id) cloud_host_id="${2:-}"; shift 2;;
      --cloud-account) cloud_account="${2:-}"; shift 2;;
      --cloud-domain-id) cloud_domain_id="${2:-}"; shift 2;;
      --cloud-project-id) cloud_project_id="${2:-}"; shift 2;;
      --cloud-name) cloud_name="${2:-}"; shift 2;;
      --cloud-display-name) cloud_display_name="${2:-}"; shift 2;;
      --cloud-cpu-speed) cloud_cpu_speed="${2:-}"; shift 2;;

      --force-block-device) force_block_device=1; shift 1;;

      *) echo "Unknown option: $1" >&2; exit 2;;
    esac
  done

  [[ -n "${vm}" && -n "${vcenter}" && -n "${dst}" ]] || { echo "init requires --vm --vcenter --dst" >&2; exit 2; }
  [[ "${mode}" == "govc" ]] || { echo "Only --mode govc is supported in v1" >&2; exit 2; }
  v2k_valid_target_provider "${target_provider}" || { echo "Invalid --target-provider: ${target_provider}" >&2; exit 2; }

  if [[ -n "${cred_file}" ]]; then
    v2k_vmware_load_cred_file "${cred_file}"
  fi

  export V2K_COMPAT_PROFILE="${compat_profile:-auto}"

  # Persist the VDDK credential file only after workdir creation is complete.
  # The older flow could run before V2K_WORKDIR was ready and hit empty or invalid paths.
  # Keep secrets out of manifest content; store them only in workdir/vddk.cred.

  # Validate & apply target overrides (CLI wins for this run)
  if [[ -n "${target_format}" ]]; then
    case "${target_format}" in
      qcow2|raw) export V2K_TARGET_FORMAT="${target_format}" ;;
      *) echo "Invalid --target-format: ${target_format} (allowed: qcow2|raw)" >&2; exit 2;;
    esac
  fi

  if [[ -n "${target_storage}" ]]; then
    case "${target_storage}" in
      file|block|rbd) export V2K_TARGET_STORAGE_TYPE="${target_storage}" ;;
      *) echo "Invalid --target-storage: ${target_storage} (allowed: file|block|rbd)" >&2; exit 2;;
    esac
  fi

  if [[ -n "${target_map_json}" ]]; then
    # Validate + normalize JSON early (requires jq)
    local map_compact
    if ! map_compact="$(printf '%s' "${target_map_json}" | jq -c '.' 2>/dev/null)"; then
      echo "Invalid --target-map-json (must be valid JSON object): ${target_map_json}" >&2
      exit 2
    fi
    export V2K_TARGET_STORAGE_MAP_JSON="${map_compact}"
  fi

  image_preallocation_resolve "${V2K_TARGET_STORAGE_TYPE:-file}" "${V2K_TARGET_FORMAT:-qcow2}" "${target_preallocation}" "${target_preallocation_set}" "" "${V2K_PREALLOCATION_SOURCE:-cli}" || return $?
  export V2K_TARGET_PREALLOCATION="${target_preallocation}" V2K_TARGET_PREALLOCATION_SET="${target_preallocation_set}"

  # Safety: block/rbd storage requires map json
  if [[ "${V2K_TARGET_STORAGE_TYPE:-file}" == "block" || "${V2K_TARGET_STORAGE_TYPE:-file}" == "rbd" ]]; then
    if [[ -z "${V2K_TARGET_STORAGE_MAP_JSON:-}" || "${V2K_TARGET_STORAGE_MAP_JSON}" == "{}" ]]; then
      echo "--target-storage block|rbd requires --target-map-json '{\"scsi0:0\":\"/dev/sdb\",\"scsi0:1\":\"rbd:pool/image\",...}'" >&2
      exit 2
    fi
  fi

  export V2K_FORCE_BLOCK_DEVICE="${force_block_device}"

  if [[ -z "${V2K_RUN_ID:-}" ]]; then
    V2K_RUN_ID="$(date +%Y%m%d-%H%M%S)-$(head -c4 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    export V2K_RUN_ID
  fi

  if [[ -z "${V2K_WORKDIR:-}" ]]; then
    # Workdir default: /var/lib/ablestack-v2k/<vm>/<run_id>
    V2K_WORKDIR="/var/lib/ablestack-v2k/${vm}/${V2K_RUN_ID}"
    export V2K_WORKDIR
  fi

  mkdir -p "${V2K_WORKDIR}"
  if [[ -z "${V2K_MANIFEST:-}" ]]; then
    V2K_MANIFEST="${V2K_WORKDIR}/manifest.json"
    export V2K_MANIFEST
  fi
  if [[ -z "${V2K_EVENTS_LOG:-}" ]]; then
    V2K_EVENTS_LOG="${V2K_WORKDIR}/events.log"
    export V2K_EVENTS_LOG
  fi

  v2k_compat_bootstrap_env "${V2K_MANIFEST:-}" "${V2K_WORKDIR:-}" || true
  v2k_compat_resolve_profile "${V2K_COMPAT_PROFILE:-auto}" "${V2K_WORKDIR:-}" "${V2K_MANIFEST:-}" 0

  if [[ -z "${vddk_cred_file}" ]]; then
    export VDDK_USER="${VDDK_USER:-${GOVC_USERNAME:-}}" VDDK_PASSWORD="${VDDK_PASSWORD:-${GOVC_PASSWORD:-}}"
  fi

  # Keep operator-supplied credential files external to the workdir.
  if [[ -n "${vddk_cred_file}" ]]; then
    [[ -r "${vddk_cred_file}" ]] || { echo "VDDK credential file is not readable" >&2; return 32; }
    export V2K_VDDK_CRED_FILE="${vddk_cred_file}"
  fi

  # ---- Resolve the VDDK(vCenter) thumbprint automatically when possible ----
  # 1) If the cred file already defines VDDK_THUMBPRINT, prefer that value.
  # 2) Otherwise compute it from V2K_VDDK_SERVER or the vCenter host with openssl.
  if [[ -n "${V2K_VDDK_CRED_FILE-}" && -f "${V2K_VDDK_CRED_FILE}" ]]; then
    # shellcheck disable=SC1090
    source "${V2K_VDDK_CRED_FILE}"
    # If the cred file contains user/server/thumbprint values, promote them into env vars.
    [[ -n "${VDDK_USER-}" ]] && export V2K_VDDK_USER="${VDDK_USER}"
    [[ -n "${VDDK_SERVER-}" ]] && export V2K_VDDK_SERVER="${VDDK_SERVER}"
    [[ -n "${VDDK_THUMBPRINT-}" ]] && export V2K_VDDK_THUMBPRINT="${VDDK_THUMBPRINT}"
  fi

  # If the thumbprint is still empty, compute it from the selected server.
  if [[ -z "${V2K_VDDK_THUMBPRINT-}" ]]; then
    local server host_from_vcenter
    server="${V2K_VDDK_SERVER-}"
    if [[ -z "${server}" ]]; then
      # Extract only the host part from GOVC_URL such as https://x.x.x.x/sdk.
      host_from_vcenter="$(printf '%s' "${GOVC_URL-}" | sed -E 's#^[a-zA-Z]+://##; s#/.*$##; s#^.*@##; s#:[0-9]+$##')"
      server="${host_from_vcenter}"
      [[ -n "${server}" ]] && export V2K_VDDK_SERVER="${server}"
    fi
    if [[ -n "${server}" ]]; then
      V2K_VDDK_THUMBPRINT="$(v2k_get_ssl_thumbprint_sha1 "${server}" || true)"
      export V2K_VDDK_THUMBPRINT
    fi
  fi

  local cloud_config_json
  cloud_config_json="$(v2k_cloud_target_config_json "${cloud_endpoint}" "${cloud_zone_id}" "${cloud_service_offering_id}" "${cloud_network_ids}" "${cloud_storage_id}" "${cloud_disk_offering_id}" "${cloud_host_id}" "${cloud_account}" "${cloud_domain_id}" "${cloud_project_id}" "${cloud_name}" "${cloud_display_name}" "${cloud_cpu_speed}")"
  if [[ "${target_provider}" == "ablestack-cloud" ]]; then
    if [[ -n "${cloud_cred_file}" ]]; then
      v2k_cloud_load_cred_file "${cloud_cred_file}"
    fi
    if [[ -z "${cloud_endpoint}" ]]; then
      cloud_endpoint="${V2K_CLOUD_ENDPOINT:-${ABLESTACK_CLOUD_ENDPOINT:-${CLOUDSTACK_ENDPOINT:-}}}"
      cloud_config_json="$(v2k_cloud_target_config_json "${cloud_endpoint}" "${cloud_zone_id}" "${cloud_service_offering_id}" "${cloud_network_ids}" "${cloud_storage_id}" "${cloud_disk_offering_id}" "${cloud_host_id}" "${cloud_account}" "${cloud_domain_id}" "${cloud_project_id}" "${cloud_name}" "${cloud_display_name}" "${cloud_cpu_speed}")"
    fi
  fi

  local inv_json
  inv_json="$(v2k_vmware_inventory_json "${vm}" "${vcenter}")"
  inv_json="$(v2k_controller_inventory "$inv_json" "${V2K_ROOT_DISK_ID:-}")" || return $?
  if [[ "${V2K_DRY_RUN:-0}" != 1 ]]; then
    local cbt_capability
    cbt_capability="$(jq -r '.vm.cbt_supported // "unknown"' <<<"$inv_json")"
    if [[ "$cbt_capability" == unknown ]]; then cbt_capability="$(v2k_govc object.collect -s -vm "$vm" capability.changeTrackingSupported)" || return 44; fi
    [[ "$cbt_capability" == true ]] || { echo 'VMWARE_CBT_UNSUPPORTED: source capability must be positively established before CBT changes' >&2; return 44; }
  fi

  local inv_esxi_version
  inv_esxi_version="$(printf '%s' "${inv_json}" | jq -r '.esxi_version // empty' 2>/dev/null || true)"
  if [[ -n "${inv_esxi_version}" ]]; then
    export V2K_COMPAT_DETECTED_ESXI_VERSION="${inv_esxi_version}"
    if [[ "${V2K_COMPAT_PROFILE:-auto}" == "auto" ]]; then
      unset V2K_COMPAT_SELECTED_PROFILE V2K_COMPAT_PROFILE_DIR V2K_GOVC_BIN V2K_PYTHON_BIN VDDK_LIBDIR V2K_NBDKIT_BIN V2K_NBDKIT_VDDK_PLUGIN
      v2k_compat_resolve_profile "auto" "${V2K_WORKDIR:-}" "" 0
    fi
  fi

  # Log after inventory-driven profile resolution so observability matches the manifest.
  v2k_event INFO "init" "" "phase_start" \
    "{\"vm\":\"${vm}\",\"vcenter\":\"${vcenter}\",\"dst\":\"${dst}\",\"mode\":\"${mode}\",\"target_provider\":\"${target_provider}\",\"target_format\":\"${V2K_TARGET_FORMAT:-qcow2}\",\"target_storage\":\"${V2K_TARGET_STORAGE_TYPE:-file}\",\"compat_requested_profile\":\"${V2K_COMPAT_PROFILE:-auto}\",\"compat_selected_profile\":\"${V2K_COMPAT_SELECTED_PROFILE:-}\"}"

  # Build manifest using inventory json + target settings (from env)
  if [[ -f "${V2K_MANIFEST}" ]]; then
    echo 'Manifest already exists; use run with the existing workdir instead of init' >&2
    return 2
  fi
  v2k_manifest_init "${V2K_MANIFEST}" "${V2K_RUN_ID}" "${V2K_WORKDIR}" "${vm}" "${vcenter}" "${mode}" "${dst}" "${inv_json}" "${target_provider}" "${cloud_config_json}"
  migration_cloud_allocation_allow_copy "${V2K_MANIFEST}" "${cloud_allocation_copy}" || return $?

  v2k_controller_prepare "${V2K_MANIFEST}" "${V2K_TARGET_DISK_CONTROLLER:-auto}" || return $?
  local controller_validation_rc=0
  if v2k_manifest_validate_source_disk_controllers "${V2K_MANIFEST}"; then
    controller_validation_rc=0
    v2k_event INFO "init" "" "source_disk_controller_validation_passed" \
      "$(jq -c '{
          supported_controllers:.runtime.source_validation.supported_controllers,
          disks:[.disks[] | {
            disk_id,
            device_key:(.device_key // ""),
            role,
            controller:(.controller.kind // "unknown")
          }]
        }' "${V2K_MANIFEST}")"
  else
    controller_validation_rc=$?
    v2k_event ERROR "init" "" "source_disk_controller_validation_failed" \
      "$(jq -c '{
          code:(.runtime.last_error.code // 44),
          reason:(.runtime.last_error.reason // "unsupported_source_disk_controller"),
          unsupported_disks:(.runtime.source_validation.unsupported_disks // []),
          action:"stop_before_cbt"
        }' "${V2K_MANIFEST}")"
    return "${controller_validation_rc}"
  fi

  if [[ "${target_provider}" == "ablestack-cloud" ]]; then
    local cloud_controller_plan_rc=0
    if v2k_cloud_target_prepare_disk_controller_plan "${V2K_MANIFEST}"; then
      cloud_controller_plan_rc=0
      v2k_event INFO "init" "" "cloud_disk_controller_plan_ready" \
        "$(jq -c '.target.cloud.disk_controller_plan' "${V2K_MANIFEST}")"
    else
      cloud_controller_plan_rc=$?
      v2k_event ERROR "init" "" "cloud_disk_controller_plan_failed" \
        "$(jq -c '{
            code:(.runtime.last_error.code // 44),
            reason:(.runtime.last_error.reason // "cloud_disk_controller_plan_failed"),
            plan:(.target.cloud.disk_controller_plan // {}),
            action:"stop_before_cbt"
          }' "${V2K_MANIFEST}")"
      return "${cloud_controller_plan_rc}"
    fi
  fi

  if [[ "${target_provider}" == "ablestack-cloud" ]]; then
    v2k_cloud_target_ensure_manifest_nic_mappings "${V2K_MANIFEST}" || exit $?
  fi
  v2k_manifest_set_compat_requested_profile "${V2K_MANIFEST}" "${V2K_COMPAT_PROFILE:-auto}"
  v2k_manifest_set_compat_selected_profile "${V2K_MANIFEST}" "${V2K_COMPAT_SELECTED_PROFILE:-}"
  v2k_manifest_set_compat_detected_vcenter_version "${V2K_MANIFEST}" "${V2K_COMPAT_DETECTED_VCENTER_VERSION:-}"
  v2k_manifest_set_compat_detected_esxi_version "${V2K_MANIFEST}" "${V2K_COMPAT_DETECTED_ESXI_VERSION:-}"
  v2k_manifest_set_compat_tool_paths "${V2K_MANIFEST}" "${V2K_COMPAT_ROOT:-}" "${V2K_GOVC_BIN:-}" "${V2K_PYTHON_BIN:-}" "${VDDK_LIBDIR:-}" "${V2K_NBDKIT_BIN:-}" "${V2K_NBDKIT_VDDK_PLUGIN:-}"
  v2k_compat_write_env "${V2K_WORKDIR}" || true
  migration_cloud_allocation_check_manifest v2k "${V2K_MANIFEST}" "${cloud_endpoint}" "${cloud_api_key}" "${cloud_secret_key}" "${cloud_cred_file}" || return $?
  v2k_controller_check_target "${V2K_MANIFEST}" "${cloud_endpoint}" "${cloud_api_key}" "${cloud_secret_key}" "${cloud_cred_file}" || return $?
  v2k_guest_config_configure "$V2K_MANIFEST" preserve || return $?
  if [[ "$(jq -r '.target.guest_config_policy // empty' "$V2K_MANIFEST")" == preserve ]]; then
    v2k_guest_config_preflight_manifest "$V2K_MANIFEST" "$cloud_endpoint" "$cloud_api_key" "$cloud_secret_key" "$cloud_cred_file" || return $?
    v2k_guest_config_collect "$V2K_MANIFEST" || return $?
  v2k_guest_config_preflight_manifest "$V2K_MANIFEST" "${cloud_endpoint:-}" "${cloud_api_key:-}" "${cloud_secret_key:-}" "${cloud_cred_file:-}" || return $?
  fi


  v2k_manifest_phase_done "${V2K_MANIFEST}" "init"

  v2k_event INFO "init" "" "phase_done" "{\"manifest\":\"${V2K_MANIFEST}\",\"workdir\":\"${V2K_WORKDIR}\"}"

  v2k_json_or_text_ok "init" \
    "{\"run_id\":\"${V2K_RUN_ID}\",\"workdir\":\"${V2K_WORKDIR}\",\"manifest\":\"${V2K_MANIFEST}\"}" \
    "Initialized. run_id=${V2K_RUN_ID} workdir=${V2K_WORKDIR}"
}

v2k_cmd_cbt() {
  v2k_require_manifest
  v2k_load_runtime_flags_from_manifest
  v2k_restore_runtime_env_from_workdir
  local action="${1:-}"
  case "${action}" in
    enable)
      v2k_event INFO "cbt_enable" "" "phase_start" "{}"
      local cbt_enable_rc=0
      if v2k_vmware_cbt_enable_all "${V2K_MANIFEST}"; then
        cbt_enable_rc=0
      else
        cbt_enable_rc=$?
        v2k_event ERROR "cbt_enable" "" "phase_failed" \
          "{\"code\":${cbt_enable_rc},\"action\":\"stop_before_base\"}"
        v2k_manifest_append_sync_issue "base" "${cbt_enable_rc}" \
          "cbt_enable_failed" '{"action":"stop_before_base"}' || true
        return "${cbt_enable_rc}"
      fi
      v2k_manifest_phase_done "${V2K_MANIFEST}" "cbt_enable"
      v2k_event INFO "cbt_enable" "" "phase_done" "{}"
      v2k_json_or_text_ok "cbt.enable" "{}" "CBT enabled (requested) and verified."
      ;;
    status)
      local s
      s="$(v2k_vmware_cbt_status_all "${V2K_MANIFEST}")"
      v2k_json_or_text_ok "cbt.status" "${s}" "${s}"
      ;;
    *)
      echo "Usage: cbt enable|status" >&2
      exit 2
      ;;
  esac
}

v2k_cmd_snapshot() {
  v2k_require_manifest
  v2k_cloud_require_unmanaged_target "$V2K_MANIFEST" || return $?
  v2k_load_runtime_flags_from_manifest
  v2k_restore_runtime_env_from_workdir
  local which="${1:-}" name=""
  local safe_mode=0
  shift || true
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --name) name="${2:-}"; shift 2;;
      --safe-mode) safe_mode=1; shift 1;;
      *) echo "Unknown option: $1" >&2; exit 2;;
    esac
  done

  export V2K_SAFE_MODE="${safe_mode}"

  case "${which}" in
    base|incr|final)
      if [[ "${which}" == "incr" ]] && v2k_should_skip_incr_phase; then
        v2k_event INFO "snapshot.incr" "" "phase_skipped_by_policy" \
          "{\"safe_mode\":${V2K_SAFE_MODE:-0},\"guestFamily\":\"$(jq -r '.source.vm.guestFamily // empty' "${V2K_MANIFEST}" 2>/dev/null || true)\"}"
        v2k_json_or_text_ok "snapshot.incr" "{}" "Snapshot incr skipped by policy."
        return 0
      fi
      if v2k_registration_keep_source_power "$V2K_MANIFEST"; then
        local prefix
        prefix="$(v2k_vmware_keep_source_snapshot_prefix "$V2K_MANIFEST")" || return $?
        name="${prefix}${which}-$(date +%Y%m%d-%H%M%S-%N)"
      elif [[ -z "${name}" ]]; then
        name="migr-${which}-$(date +%Y%m%d-%H%M%S)"
      fi
      v2k_event INFO "snapshot.${which}" "" "phase_start" "{\"name\":\"${name}\"}"
      v2k_vmware_snapshot_create "${V2K_MANIFEST}" "${which}" "${name}"
      v2k_manifest_snapshot_set "${V2K_MANIFEST}" "${which}" "${name}"
      v2k_event INFO "snapshot.${which}" "" "phase_done" "{\"name\":\"${name}\"}"
      v2k_json_or_text_ok "snapshot.${which}" "{\"name\":\"${name}\"}" "Snapshot created: ${name}"
      ;;
    *)
      echo "Usage: snapshot base|incr|final [--name X]" >&2
      exit 2
      ;;
  esac
}

v2k_prepare_cbt_change_ids_for_sync() {
  local manifest="$1" which="$2"
  # For incr/final we must ensure changeId fields exist for CBT-enabled disks.
  # This prevents "empty changeId" runs and stabilizes incremental logic.
  #
  # NOTE: actual 'changeId advancement' is expected to be performed by the
  # patch pipeline (vmware_changed_areas.py + transfer_patch.sh) and persisted
  # into manifest. Here we only ensure initialization.
  if [[ "${which}" == "incr" || "${which}" == "final" ]]; then
    v2k_manifest_ensure_cbt_change_ids "${manifest}"
  fi
}

v2k_prepare_cbt_change_ids_after_base() {
  local manifest="$1"
  # After base sync completes, initialize base/last changeId for CBT-enabled disks.
  # This makes the next incr sync deterministic even if the patch pipeline expects
  # non-empty last_change_id.
  v2k_manifest_ensure_cbt_change_ids "${manifest}"
}

v2k_maybe_force_cleanup() {
  # force cleanup ONLY this run namespace
  if [[ "${V2K_FORCE_CLEANUP:-0}" -eq 1 ]]; then
    v2k_event WARN "runtime" "" "force_cleanup" "{\"run_id\":\"${V2K_RUN_ID:-}\"}"
    v2k_force_cleanup_run "${V2K_RUN_ID:-}" || true
  fi
}

v2k_force_cleanup_run() {
  # Idempotent cleanup for a given run-id namespace.
  # - Never hard-fail the caller.
  # - Best-effort: stop processes, detach devices, remove temp artifacts.
  local run_id="${1:-}"
  local workdir=""
  local manifest=""

  # If current env is set, prefer it. Otherwise try to locate by run-id.
  if [[ -n "${V2K_WORKDIR:-}" && -d "${V2K_WORKDIR}" ]]; then
    workdir="${V2K_WORKDIR}"
  elif [[ -n "${run_id}" ]]; then
    # Best-effort discovery (do not scan entire FS aggressively)
    # Default root used by init: /var/lib/ablestack-v2k/<vm>/<run_id>
    workdir="$(find /var/lib/ablestack-v2k -maxdepth 3 -type d -name "${run_id}" 2>/dev/null | head -n1 || true)"
  fi

  if [[ -n "${workdir}" && -f "${workdir}/manifest.json" ]]; then
    manifest="${workdir}/manifest.json"
  else
    manifest="${V2K_MANIFEST:-}"
  fi

  # Observability
  v2k_event WARN "cleanup" "" "force_cleanup_run_start" \
    "{\"run_id\":\"${run_id}\",\"workdir\":\"${workdir}\",\"manifest\":\"${manifest}\"}"

  set +e

  # 1) Stop nbdkit processes referenced by pidfiles in workdir (preferred)
  if [[ -n "${workdir}" ]]; then
    local pidf pid
    for pidf in "${workdir}"/nbdkit*.pid "${workdir}"/qemu-nbd*.pid "${workdir}"/*.pid; do
      [[ -f "${pidf}" ]] || continue
      pid="$(cat "${pidf}" 2>/dev/null || true)"
      if [[ -n "${pid}" && "${pid}" =~ ^[0-9]+$ ]]; then
        kill -TERM "${pid}" >/dev/null 2>&1 || true
        sleep 0.2
        kill -KILL "${pid}" >/dev/null 2>&1 || true
        v2k_event INFO "cleanup" "" "force_cleanup_kill_pidfile" \
          "{\"pidfile\":\"${pidf}\",\"pid\":\"${pid}\"}"
      fi
    done
  fi

  # ==============================================================================
  # [Disabled] Defensive process-kill block for run-id/workdir patterns.
  # Root cause: broad pattern kills can terminate the parent sudo shell or this script itself.
  # That can abort the session while stale helper processes are still being cleaned up elsewhere.
  # ==============================================================================
  # [FIX] Do not kill myself (current PID $$) via pkill -f pattern match
  #if [[ -n "${run_id}" ]]; then
    # Keep the current process ($$) excluded if this block is ever re-enabled.
  #  pgrep -f "ablestack_v2k.*${run_id}" | grep -v "^$$\$" | xargs -r kill -TERM >/dev/null 2>&1 || true
  #fi
  # [Disabled] The workdir-based variant has the same self-kill risk.
  #if [[ -n "${workdir}" ]]; then
  #  pgrep -f "${workdir}" | grep -v "^$$\$" | xargs -r kill -TERM >/dev/null 2>&1 || true
  #fi

  # 3) Detach loop devices bound to files under workdir (best-effort)
  if command -v losetup >/dev/null 2>&1 && [[ -n "${workdir}" ]]; then
    local loop
    while read -r loop; do
      [[ -n "${loop}" ]] || continue
      losetup -d "${loop}" >/dev/null 2>&1 || true
      v2k_event INFO "cleanup" "" "force_cleanup_loop_detach" "{\"loop\":\"${loop}\"}"
    done < <(losetup -a 2>/dev/null | awk -v wd="${workdir}" '$0 ~ wd {sub(/:.*/,"",$1); print $1}')
  fi

  # [DISABLED] Concurrent Safety Fix: Do not sweep global /tmp mounts.
  # This kills other running VMs' bootstrap processes. rely on per-process trap cleanup.  
  # 4) Unmount any mountpoints under /tmp/v2k_* that might be left behind
  #if command -v findmnt >/dev/null 2>&1; then
  #  local mp
  #  while read -r mp; do
  #    [[ -n "${mp}" ]] || continue
  #    umount -R -l "${mp}" >/dev/null 2>&1 || umount -l "${mp}" >/dev/null 2>&1 || true
  #    v2k_event INFO "cleanup" "" "force_cleanup_umount" "{\"path\":\"${mp}\"}"
  #  done < <(findmnt -rn -o TARGET 2>/dev/null | grep -E '^/tmp/v2k_(root|boot|lvm)\.' || true)
  #fi

  # 5) Clean workdir-local temp artifacts (do NOT remove workdir itself here)
  if [[ -n "${workdir}" ]]; then
    rm -f "${workdir}"/nbdkit*.sock "${workdir}"/nbdkit*.uri "${workdir}"/*.lock \
          "${workdir}"/*.tmp "${workdir}"/*.json.tmp >/dev/null 2>&1 || true
  fi

  set -e 2>/dev/null || true
  v2k_event WARN "cleanup" "" "force_cleanup_run_done" \
    "{\"run_id\":\"${run_id}\",\"workdir\":\"${workdir}\"}"
  return 0
}

v2k_cmd_sync() {
  local manifest="${V2K_MANIFEST}"
  local force_cleanup=0
  local safe_mode=0
  : "${V2K_BASE_METHOD:=nbdcopy}"

  v2k_require_manifest
  v2k_load_runtime_flags_from_manifest
  v2k_restore_runtime_env_from_workdir
  local which="${1:-}" jobs=1 coalesce_gap=$((64*1024)) chunk=$((4*1024*1024))
  shift || true
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --jobs) jobs="${2:-}"; shift 2;;
      --coalesce-gap) coalesce_gap="${2:-}"; shift 2;;
      --chunk) chunk="${2:-}"; shift 2;;
      --force-cleanup) force_cleanup=1; shift 1;;
      --safe-mode) safe_mode=1; shift 1;;
      *) echo "Unknown option: $1" >&2; exit 2;;
    esac
  done

  export V2K_SAFE_MODE="${safe_mode}"

  export V2K_FORCE_CLEANUP="${force_cleanup}"
  v2k_maybe_force_cleanup

  v2k_event INFO "sync.${which}" "" "policy_evaluation" \
    "{\"safe_mode\":${V2K_SAFE_MODE:-0},\"guestFamily\":\"$(jq -r '.source.vm.guestFamily // empty' "${V2K_MANIFEST}")\"}"

  # Policy: skip incr sync for linuxGuest or safe-mode
  if [[ "${which}" == "incr" ]] && v2k_should_skip_incr_phase; then
    v2k_event INFO "sync.incr" "" "phase_skipped_by_policy" \
      "{\"safe_mode\":${V2K_SAFE_MODE:-0},\"guestFamily\":\"$(jq -r '.source.vm.guestFamily // empty' "${V2K_MANIFEST}" 2>/dev/null || true)\"}"
    v2k_json_or_text_ok "sync.incr" "{}" "Incr sync skipped by policy."
    return 0
  fi

  v2k_prepare_cbt_change_ids_for_sync "${V2K_MANIFEST}" "${which}"

  # --------------------------------------------------
  # Pre-check for incr/final (CBT safety guard)
  # --------------------------------------------------
  if [[ "${which}" == "incr" || "${which}" == "final" ]]; then
    if ! v2k_should_skip_incr_phase; then
      if ! jq -e '
        .disks[]
        | select(.cbt.enabled == true)
        | .cbt.last_change_id
        | length > 0
      ' "${V2K_MANIFEST}" >/dev/null 2>&1; then
        echo "CBT changeId missing for ${which} sync. Refusing to run to avoid full-disk copy." >&2
        # Observability: emit explicit event + persist into manifest runtime for status reporting.
        v2k_event WARN "sync.${which}" "" "cbt_change_id_missing" \
          "{\"which\":\"${which}\",\"code\":44,\"action\":\"refuse_to_run\"}"
        v2k_manifest_append_sync_issue "${which}" 44 "cbt_change_id_missing" \
          "{\"action\":\"refuse_to_run\",\"note\":\"caller may continue to cutover\"}" \
          || true
        return 44
      fi
    fi
  fi

  case "${which}" in
    base)
      v2k_event INFO "sync.base" "" "phase_start" "{\"jobs\":${jobs}}"

      # Establish and validate the CBT baseline against the base snapshot before
      # copying any disk data. Unsupported controllers or missing changeIds must
      # fail before a long base transfer can misleadingly reach 100%.
      local py_script_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/vmware_changed_areas.py"
      v2k_manifest_fetch_and_save_base_change_ids "${V2K_MANIFEST}" "${py_script_path}"

      v2k_transfer_base_all "${V2K_MANIFEST}" "${jobs}"

      v2k_prepare_cbt_change_ids_after_base "${V2K_MANIFEST}"
      v2k_manifest_phase_done "${V2K_MANIFEST}" "base_sync"
      v2k_event INFO "sync.base" "" "phase_done" "{}"
      v2k_json_or_text_ok "sync.base" "{}" "Base sync done."
      ;;
    incr|final)
      v2k_event INFO "sync.${which}" "" "phase_start" \
        "{\"jobs\":${jobs},\"coalesce_gap\":${coalesce_gap},\"chunk\":${chunk}}"
      v2k_transfer_patch_all "${V2K_MANIFEST}" "${which}" "${jobs}" "${coalesce_gap}" "${chunk}"
      v2k_manifest_phase_done "${V2K_MANIFEST}" "${which}_sync"
      v2k_event INFO "sync.${which}" "" "phase_done" "{}"
      v2k_json_or_text_ok "sync.${which}" "{}" "${which} sync done."
      ;;
    *)
      echo "Usage: sync base|incr|final [--jobs N] [--coalesce-gap BYTES] [--chunk BYTES]" >&2
      exit 2
      ;;
  esac
}

v2k_cmd_verify() {
  v2k_require_manifest
  v2k_load_runtime_flags_from_manifest
  v2k_restore_runtime_env_from_workdir
  local mode="quick" samples=64
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --mode) mode="${2:-}"; shift 2;;
      --samples) samples="${2:-}"; shift 2;;
      *) echo "Unknown option: $1" >&2; exit 2;;
    esac
  done

  v2k_event INFO "verify" "" "phase_start" "{\"mode\":\"${mode}\",\"samples\":${samples}}"
  local out
  out="$(v2k_verify "${V2K_MANIFEST}" "${mode}" "${samples}")"
  v2k_event INFO "verify" "" "phase_done" "{}"
  v2k_json_or_text_ok "verify" "${out}" "${out}"
}

v2k_cutover_prepare_rbd_mappings() {
  local manifest="$1"
  local st count i disk_id target_path size_bytes mapped_path stable_path

  st="$(jq -r '.target.storage.type // "file"' "${manifest}" 2>/dev/null || echo "file")"
  [[ "${st}" == "rbd" ]] || return 0

  count="$(jq -r '.disks | length' "${manifest}" 2>/dev/null || echo 0)"
  for ((i=0;i<count;i++)); do
    disk_id="$(jq -r ".disks[$i].disk_id // empty" "${manifest}" 2>/dev/null || true)"
    target_path="$(jq -r ".disks[$i].transfer.target_path // empty" "${manifest}" 2>/dev/null || true)"
    size_bytes="$(jq -r ".disks[$i].size_bytes // 0" "${manifest}" 2>/dev/null || echo 0)"

    [[ -n "${disk_id}" && -n "${target_path}" ]] || continue

    prepare_target_device --kind rbd-mapped --path "${target_path}" --size-bytes "${size_bytes}" --no-register-cleanup >/dev/null
    mapped_path="${V2K_TARGET_BLOCKDEV:-}"
    [[ -n "${mapped_path}" && -b "${mapped_path}" ]] || {
      v2k_event ERROR "cutover" "${disk_id}" "rbd_map_missing" "{\"target\":\"${target_path}\",\"mapped\":\"${mapped_path}\"}"
      return 1
    }

    stable_path="$(_v2k_rbd_dev_path_from_uri "${target_path}")"
    v2k_manifest_set_rbd_mapped_device "${manifest}" "${disk_id}" "${target_path}" "${stable_path}"
    v2k_event INFO "cutover" "${disk_id}" "rbd_map_ready" "{\"target\":\"${target_path}\",\"mapped\":\"${mapped_path}\",\"stable_path\":\"${stable_path}\"}"
  done
}

v2k_windows_winpe_bootstrap_libvirt() {
  local manifest="$1"
  local vm="$2"
  local winpe_iso="$3"
  local virtio_iso="$4"
  local winpe_timeout="$5"
  local undefine_after="${6:-0}"

  local winpe_iso_resolved virtio_iso_resolved cdrom0 cdrom1 fw sb
  winpe_iso_resolved="$(v2k_resolve_winpe_iso "${winpe_iso}" || true)"
  virtio_iso_resolved="$(v2k_resolve_virtio_iso "${virtio_iso}" || true)"

  if [[ -z "${winpe_iso_resolved}" || ! -f "${winpe_iso_resolved}" ]]; then
    echo "WinPE ISO not found. Expected ${winpe_iso}. Set --winpe-iso or install WinPE ISO under /usr/share/ablestack/v2k/." >&2
    return 71
  fi

  if [[ -z "${virtio_iso_resolved}" || ! -f "${virtio_iso_resolved}" ]]; then
    echo "VirtIO ISO not found. Expected ${virtio_iso}. Set --virtio-iso or install it under /usr/share/virtio-win/." >&2
    return 72
  fi
  if [[ -n "${V2K_WINPE_PREFLIGHT_PATH:-}" ]] \
      && ! v2k_verify_preflight_iso_unchanged \
        "WinPE" "${winpe_iso_resolved}" \
        "${V2K_WINPE_PREFLIGHT_PATH}" "${V2K_WINPE_PREFLIGHT_SHA256:-}"; then
    return 71
  fi
  if [[ -n "${V2K_VIRTIO_PREFLIGHT_PATH:-}" ]] \
      && ! v2k_verify_preflight_iso_unchanged \
        "VirtIO" "${virtio_iso_resolved}" \
        "${V2K_VIRTIO_PREFLIGHT_PATH}" "${V2K_VIRTIO_PREFLIGHT_SHA256:-}"; then
    return 72
  fi

  v2k_event INFO "winpe" "" "phase_start" \
    "{\"vm\":\"${vm}\",\"winpe_iso\":\"${winpe_iso_resolved}\",\"virtio_iso\":\"${virtio_iso_resolved}\",\"timeout\":${winpe_timeout}}"

  fw="$(jq -r '.source.vm.firmware // empty' "${manifest}" 2>/dev/null || true)"
  sb="$(jq -r '.source.vm.secure_boot // false' "${manifest}" 2>/dev/null || true)"
  case "${sb}" in true|1|yes|on) sb=1 ;; *) sb=0 ;; esac

  if [[ "${fw}" == "efi" && "${sb}" -eq 1 ]]; then
    v2k_event INFO "winpe" "" "secureboot_temp_disable" "{\"vm\":\"${vm}\"}"
    v2k_target_set_uefi_secureboot "${vm}" 0
  fi

  v2k_target_set_boot_cdrom_only "${vm}"

  cdrom0="$(v2k_target_attach_cdrom "${vm}" "${winpe_iso_resolved}")"
  cdrom1="$(v2k_target_attach_cdrom "${vm}" "${virtio_iso_resolved}")"

  virsh start "${vm}" >/dev/null 2>&1 || true
  v2k_target_send_key_space "${vm}" 15

  if v2k_target_wait_shutdown "${vm}" "${winpe_timeout}"; then
    v2k_event INFO "winpe" "" "phase_done" "{\"vm\":\"${vm}\"}"
  else
    v2k_event ERROR "winpe" "" "phase_timeout" "{\"vm\":\"${vm}\",\"timeout\":${winpe_timeout}}"
    v2k_target_detach_disk "${vm}" "${cdrom1}" || true
    v2k_target_detach_disk "${vm}" "${cdrom0}" || true
    v2k_target_set_boot_hd "${vm}" || true
    if [[ "${fw}" == "efi" && "${sb}" -eq 1 ]]; then
      v2k_target_set_uefi_secureboot "${vm}" 1 || true
    fi
    if [[ "${undefine_after}" -eq 1 ]]; then
      v2k_target_undefine_libvirt "${vm}" || true
    fi
    return 63
  fi

  v2k_target_detach_disk "${vm}" "${cdrom1}" || true
  v2k_target_detach_disk "${vm}" "${cdrom0}" || true
  v2k_target_set_boot_hd "${vm}"

  if [[ "${fw}" == "efi" && "${sb}" -eq 1 ]]; then
    v2k_event INFO "winpe" "" "secureboot_restore" "{\"vm\":\"${vm}\"}"
    v2k_target_set_uefi_secureboot "${vm}" 1
  fi

  if [[ "${undefine_after}" -eq 1 ]]; then
    v2k_target_undefine_libvirt "${vm}" || true
  fi
}

v2k_cloud_windows_winpe_bootstrap() (
  # Image leases and their descriptors belong only to this bootstrap process.
  trap - EXIT
  local winpe_iso="$1"
  local virtio_iso="$2"
  local winpe_timeout="$3"
  local tmp_manifest tmp_vm xml_path base_name owned_krbd=0 lease_fd uri state rc=0

  mkdir -p "${V2K_WORKDIR}/artifacts"
  base_name="$(jq -r '.target.cloud.name // .source.vm.name // "v2k-winpe"' "${V2K_MANIFEST}")"
  base_name="$(printf '%s' "${base_name}" | tr -cs '[:alnum:]_.-' '-' | sed 's/^-//; s/-$//')"
  base_name="${base_name:-v2k-winpe}"
  tmp_vm="v2k-winpe-${base_name}"
  tmp_vm="${tmp_vm:0:60}"
  tmp_manifest="${V2K_WORKDIR}/artifacts/${tmp_vm}.manifest.json"

  if jq -e '.target.storage.type=="rbd" and .target.guest_config_policy=="preserve"' "$V2K_MANIFEST" >/dev/null; then
    owned_krbd=1
    install -d -m 0700 /var/lock/ablestack-rbd-preparation
    while IFS= read -r uri; do
      exec {lease_fd}>"/var/lock/ablestack-rbd-preparation/$(printf '%s' "${uri#rbd:}" | sha256sum | cut -d' ' -f1).lock"
      flock -n "$lease_fd" || { echo 'RBD_PREPARATION_IMAGE_BUSY' >&2; return 44; }
    done < <(jq -r '.disks[].transfer.target_path' "$V2K_MANIFEST")
    state="$(LC_ALL=C virsh -c "${V2K_LIBVIRT_URI:-qemu:///system}" domstate "$tmp_vm" 2>/dev/null || true)"
    [[ -z "$state" || "$state" == 'shut off' ]] || { echo 'RBD_WINPE_STILL_ACTIVE' >&2; return 44; }
    v2k_guest_config_python guest_configuration_rbd.py winpe-release --manifest "$V2K_MANIFEST" || return $?
    v2k_guest_config_python guest_configuration_rbd.py winpe-idle --manifest "$V2K_MANIFEST" || return $?
  fi
  v2k_cutover_prepare_rbd_mappings "$V2K_MANIFEST" || rc=$?
  if [[ "$owned_krbd" == 1 ]]; then
    v2k_guest_config_python guest_configuration_rbd.py winpe-record --manifest "$V2K_MANIFEST" || return $?
  fi
  [[ "$rc" == 0 ]] || { echo 'Failed to prepare Cloud WinPE RBD mappings.' >&2; return 66; }

  jq --arg vm "${tmp_vm}" '.target.libvirt.name = $vm' "${V2K_MANIFEST}" > "${tmp_manifest}"

  v2k_event INFO "cutover" "" "cloud_winpe_bootstrap_requested" "{\"vm\":\"${tmp_vm}\"}"
  v2k_target_undefine_libvirt "${tmp_vm}" || true

  xml_path="$(v2k_target_generate_libvirt_xml "${tmp_manifest}")"
  if v2k_target_define_libvirt "${xml_path}"; then
    v2k_event INFO "cutover" "" "cloud_winpe_libvirt_defined" "{\"vm\":\"${tmp_vm}\",\"xml_path\":\"${xml_path}\"}"
  else
    echo "Cloud WinPE temporary libvirt define failed." >&2
    return 65
  fi

  v2k_windows_winpe_bootstrap_libvirt "${tmp_manifest}" "${tmp_vm}" "${winpe_iso}" "${virtio_iso}" "${winpe_timeout}" 1 || rc=$?
  if [[ "$owned_krbd" == 1 ]]; then
    state="$(LC_ALL=C virsh -c "${V2K_LIBVIRT_URI:-qemu:///system}" domstate "$tmp_vm" 2>/dev/null || true)"
    if [[ -z "$state" || "$state" == 'shut off' ]]; then
      v2k_guest_config_python guest_configuration_rbd.py winpe-release --manifest "$V2K_MANIFEST" || return $?
    fi
  fi
  return "$rc"
)

v2k_bootstrap_fallback_enabled() {
  local policy="${1:-sata}"
  case "${policy}" in
    sata|auto|"") return 0 ;;
    off|none|false|0) return 1 ;;
    *)
      echo "Invalid bootstrap fallback policy: ${policy}" >&2
      return 2
      ;;
  esac
}

v2k_select_bootstrap_fallback() {
  local manifest="$1" phase="$2" code="$3" reason="$4" policy="${5:-sata}"
  local bus="sata" provider
  provider="$(jq -r '.target.provider // "libvirt"' "${manifest}" 2>/dev/null || echo libvirt)"

  if jq -e '.target.disk_controller_plan.version == 1' "$manifest" >/dev/null; then
    echo "DISK_CONTROLLER_POLICY: bootstrap failed for the frozen target driver; retry with a qualified policy in a new workdir" >&2
    return 1
  fi

  # Cloud migrations always hand a degraded VM to an engineer for inspection.
  # The opt-out remains available only for direct libvirt targets.
  if [[ "${provider}" != "ablestack-cloud" ]] && ! v2k_bootstrap_fallback_enabled "${policy}"; then
    return 1
  fi

  if [[ "${provider}" == "ablestack-cloud" ]]; then
    if ! v2k_cloud_target_apply_disk_controller_override \
        "${manifest}" "${bus}" "bootstrap_sata_fallback" \
        "${phase}" "${code}" "${reason}"; then
      v2k_event ERROR "cutover" "" "bootstrap_fallback_controller_plan_failed" \
        "$(jq -nc --arg bus "${bus}" --arg phase "${phase}" \
          '{bus:$bus,phase:$phase,action:"stop_before_cloud_deploy"}')" || true
      return 1
    fi
  else
    v2k_manifest_runtime_set "${manifest}" ".runtime.bootstrap_fallback" \
      "$(jq -nc \
        --arg bus "${bus}" \
        --arg phase "${phase}" \
        --arg reason "${reason}" \
        --argjson code "${code}" \
        '{enabled:true,bus:$bus,scope:"all-disks",phase:$phase,code:$code,reason:$reason}')" || return 1
  fi
  v2k_event WARN "cutover" "" "bootstrap_fallback_selected" \
    "$(jq -nc \
      --arg bus "${bus}" \
      --arg phase "${phase}" \
      --arg reason "${reason}" \
      --argjson code "${code}" \
      '{bus:$bus,phase:$phase,code:$code,reason:$reason}')" || true
  if [[ "${V2K_JSON_OUT:-0}" -ne 1 ]]; then
    echo "[v2k] ${reason}. Falling back to SATA disk controller."
  fi
  return 0
}

v2k_cloud_record_boot_readiness_ready() {
  local manifest="$1" guest_class="$2" method="$3"
  v2k_manifest_runtime_set "${manifest}" ".runtime.cloud.readiness" \
    "$(jq -nc --arg guest_class "${guest_class}" --arg method "${method}" '
      {
        status:"ready",
        inspection_required:false,
        components:{
          boot:{status:"ready",guest_class:$guest_class,method:$method},
          controller:{status:"ready"}
        }
      }')"
}

v2k_libvirt_redefine_with_bootstrap_fallback() {
  local manifest="$1" vcpu="$2" memory="$3" bridge="$4" vlan="$5" network="$6"
  local vm xml_path
  vm="$(jq -r '.target.libvirt.name' "${manifest}")"
  v2k_target_undefine_libvirt "${vm}" || true
  if [[ -n "${bridge}" ]]; then
    xml_path="$(v2k_target_generate_libvirt_xml "${manifest}" \
      --vcpu "${vcpu}" --memory "${memory}" \
      --bridge "${bridge}" $( [[ -n "${vlan}" ]] && echo --vlan "${vlan}" ) \
    )"
  else
    xml_path="$(v2k_target_generate_libvirt_xml "${manifest}" \
      --vcpu "${vcpu}" --memory "${memory}" \
      --network "${network}" \
    )"
  fi
  v2k_target_define_libvirt "${xml_path}"
}

# Save the requested name before asking vCenter to create the snapshot. If
# the response is lost, a retry can find the same snapshot and pin its MoRef.
v2k_keep_source_final_snapshot() {
  local manifest="$1" name ref expected power_state
  name="$(jq -r '.runtime.keep_source_snapshot.name // empty' "$manifest")"
  expected="$(jq -r '.runtime.keep_source_snapshot.ref // empty' "$manifest")"
  if [[ -z "$name" ]]; then
    power_state="$(v2k_vmware_vm_power_state "$manifest")"
    case "$power_state" in
      poweredOn|poweredOff|on|off) ;;
      *) echo 'Cannot observe the VMware source power state before taking its disk snapshot.' >&2; return 60;;
    esac
    local prefix
    prefix="$(v2k_vmware_keep_source_snapshot_prefix "$manifest")" || return $?
    name="${prefix}final-$(date +%Y%m%d-%H%M%S-%N)"
    v2k_manifest_runtime_set "$manifest" '.runtime.keep_source_snapshot' \
      "$(jq -nc --arg name "$name" --arg power "$power_state" '{name:$name,source_power_state:$power}')" || return $?
    v2k_event INFO cutover '' keep_vmware_source_power "$(jq -nc --arg power "$power_state" '{state:$power}')"
  fi
  ref="$(v2k_vmware_snapshot_moref_by_name "$manifest" "$name")" || return $?
  if [[ -n "$expected" ]]; then
    if [[ "$ref" == "$expected" ]]; then return 0; fi
    echo 'The recorded VMware source snapshot was removed or replaced.' >&2
    return 60
  fi
  if [[ -z "$ref" ]]; then
    v2k_vmware_snapshot_create "$manifest" final "$name" || return $?
    ref="$(v2k_vmware_snapshot_moref_by_name "$manifest" "$name")" || return $?
  fi
  if [[ -z "$ref" || "$ref" == null ]]; then
    echo 'Could not resolve the VMware source disk snapshot for registration.' >&2
    return 60
  fi
  v2k_manifest_record_keep_source_snapshot "$manifest" "$name" "$ref"
}

v2k_cmd_cutover() {
  v2k_require_manifest
  migration_disk_cache_configure v2k "${V2K_MANIFEST}" || return $?
  v2k_load_runtime_flags_from_manifest
  v2k_restore_runtime_env_from_workdir
  local shutdown="guest" shutdown_explicit=0 define_only=0 apply_define=0 start_vm=0
  local target_provider="" target_provider_arg_set=0
  local cloud_endpoint="" cloud_api_key="" cloud_secret_key="" cloud_cred_file=""
  local cloud_zone_id="" cloud_service_offering_id="" cloud_network_ids="" cloud_storage_id=""
  local cloud_disk_offering_id="" cloud_host_id="" cloud_account="" cloud_domain_id="" cloud_project_id=""
  local cloud_name="" cloud_display_name="" cloud_cpu_speed="" cloud_config_arg_set=0
  local safe_mode=0
  local winpe_bootstrap=1
  local winpe_cli_set=0 start_cli_set=0
  local winpe_iso=""
  local virtio_iso=""
  local winpe_timeout=600
  local shutdown_force=1 shutdown_timeout=300
  local vcpu=2 memory=2048
  local vcpu_set=0 memory_set=0
  local network="default" bridge="" vlan=""
  local force_cleanup=0
  local bootstrap_fallback="${V2K_BOOTSTRAP_FALLBACK:-sata}"

  #Linux bootstrap (host-chroot initramfs rebuild)
  local linux_bootstrap=-1

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --target-disk-cache) migration_disk_cache_enum "${2:-}" || return $?; export V2K_TARGET_DISK_CACHE="$2"; shift 2;;
      --guest-config-policy) v2k_guest_config_policy "${2:-}" || return $?; export V2K_GUEST_CONFIG_POLICY="$2"; shift 2;;
      --guest-config-map-json) export V2K_GUEST_CONFIG_MAP_JSON="${2:-}"; shift 2;;
      --guest-config-timeout) v2k_guest_config_timeout_validate "${2:-}" || return $?; export V2K_GUEST_CONFIG_TIMEOUT="$2"; shift 2;;
      --source-guest-user) export V2K_SOURCE_GUEST_USER="${2:-}"; shift 2;;
      --source-guest-password-fd) [[ "${2:-}" =~ ^[0-9]+$ ]] || return 44; export V2K_SOURCE_GUEST_PASSWORD_FD="$2"; shift 2;;
      --shutdown) shutdown="${2:-}"; shutdown_explicit=1; shift 2;;
      --shutdown-force) shutdown_force=1; shift 1;;
      --shutdown-timeout) shutdown_timeout="${2:-}"; shift 2;;
      --define-only) define_only=1; shift 1;;
      --apply) apply_define=1; shift 1;;
      --start) start_vm=1; apply_define=1; start_cli_set=1; shift 1;;
      --vcpu) vcpu="${2:-}"; vcpu_set=1; shift 2;;
      --memory) memory="${2:-}"; memory_set=1; shift 2;;
      --network) network="${2:-}"; shift 2;;
      --bridge) bridge="${2:-}"; shift 2;;
      --vlan) vlan="${2:-}"; shift 2;;
      --winpe-bootstrap)
        winpe_bootstrap=1
        winpe_cli_set=1
        shift 1
        ;;
      --no-winpe-bootstrap)
        winpe_bootstrap=0
        winpe_cli_set=1
        shift 1
        ;;
      --winpe-iso) winpe_iso="${2:-}"; shift 2;;
      --virtio-iso) virtio_iso="${2:-}"; shift 2;;
      --winpe-timeout) winpe_timeout="${2:-}"; shift 2;;
      --safe-mode) safe_mode=1; shift 1;;
      --linux-bootstrap)
        linux_bootstrap=1
        shift 1
        ;;
      --no-linux-bootstrap)
        linux_bootstrap=0
        shift 1
        ;;
      --bootstrap-fallback)
        bootstrap_fallback="${2:-}"
        case "${bootstrap_fallback}" in
          sata|auto|off|none|false|0) ;;
          *) echo "Invalid --bootstrap-fallback: ${bootstrap_fallback}" >&2; exit 2 ;;
        esac
        shift 2
        ;;
      --no-bootstrap-fallback)
        bootstrap_fallback="off"
        shift 1
        ;;
      --target-provider) target_provider="${2:-}"; target_provider_arg_set=1; shift 2;;
      --cloud-endpoint) cloud_endpoint="${2:-}"; cloud_config_arg_set=1; shift 2;;
      --cloud-api-key) cloud_api_key="${2:-}"; shift 2;;
      --cloud-secret-key) cloud_secret_key="${2:-}"; shift 2;;
      --cloud-cred-file) cloud_cred_file="${2:-}"; shift 2;;
      --cloud-zone-id) cloud_zone_id="${2:-}"; cloud_config_arg_set=1; shift 2;;
      --cloud-service-offering-id) cloud_service_offering_id="${2:-}"; cloud_config_arg_set=1; shift 2;;
      --cloud-network-id)
        cloud_network_ids="${cloud_network_ids:+${cloud_network_ids},}${2:-}"
        cloud_config_arg_set=1
        shift 2
        ;;
      --cloud-network-ids) cloud_network_ids="${2:-}"; cloud_config_arg_set=1; shift 2;;
      --cloud-storage-id) cloud_storage_id="${2:-}"; cloud_config_arg_set=1; shift 2;;
      --cloud-disk-offering-id) cloud_disk_offering_id="${2:-}"; cloud_config_arg_set=1; shift 2;;
      --cloud-host-id) cloud_host_id="${2:-}"; cloud_config_arg_set=1; shift 2;;
      --cloud-account) cloud_account="${2:-}"; cloud_config_arg_set=1; shift 2;;
      --cloud-domain-id) cloud_domain_id="${2:-}"; cloud_config_arg_set=1; shift 2;;
      --cloud-project-id) cloud_project_id="${2:-}"; cloud_config_arg_set=1; shift 2;;
      --cloud-name) cloud_name="${2:-}"; cloud_config_arg_set=1; shift 2;;
      --cloud-display-name) cloud_display_name="${2:-}"; cloud_config_arg_set=1; shift 2;;
      --cloud-cpu-speed) cloud_cpu_speed="${2:-}"; cloud_config_arg_set=1; shift 2;;

      --force-cleanup) force_cleanup=1; shift 1;;
      *) echo "Unknown option: $1" >&2; exit 2;;
    esac
  done

  export V2K_SAFE_MODE="${safe_mode}"

  if [[ "${target_provider_arg_set}" -eq 1 || "${cloud_config_arg_set}" -eq 1 ]]; then
    local cloud_config_json
    cloud_config_json="$(v2k_cloud_target_config_json "${cloud_endpoint}" "${cloud_zone_id}" "${cloud_service_offering_id}" "${cloud_network_ids}" "${cloud_storage_id}" "${cloud_disk_offering_id}" "${cloud_host_id}" "${cloud_account}" "${cloud_domain_id}" "${cloud_project_id}" "${cloud_name}" "${cloud_display_name}" "${cloud_cpu_speed}")"
    v2k_cloud_target_apply_manifest_config "${V2K_MANIFEST}" "$(if [[ "${target_provider_arg_set}" -eq 1 ]]; then printf '%s' "${target_provider}"; else printf ''; fi)" "${cloud_config_json}"
  fi
  target_provider="$(jq -r '.target.provider // "libvirt"' "${V2K_MANIFEST}")"
  v2k_valid_target_provider "${target_provider}" || { echo "Invalid target provider in manifest: ${target_provider}" >&2; exit 2; }
  if [[ "${target_provider}" == "libvirt" && "${apply_define}" -eq 1 && "${start_vm}" -eq 0 ]]; then
    define_only=1
  fi

  if v2k_guest_config_registration_only "$V2K_MANIFEST" && [[ "$start_vm" == 1 ]]; then
    echo 'Mold registration only cannot start the target VM.' >&2
    return 44
  fi

  case "$shutdown" in
    manual|guest|poweroff) ;;
    *) echo 'Unknown VMware source shutdown policy.' >&2; return 44;;
  esac
  if v2k_registration_keep_source_power "$V2K_MANIFEST"; then
    if [[ "$shutdown_explicit" == 1 ]]; then
      echo 'The stored VMware source power policy cannot be changed to shutdown.' >&2
      return 44
    fi
    shutdown=keep-source
  fi

  # Once import has been attempted, reconcile only through Mold APIs.
  # Never shut down the source again or patch/bootstrap an owned image.
  if v2k_cloud_handoff_started "$V2K_MANIFEST"; then
    [[ "$target_provider" == ablestack-cloud ]] || { echo 'CLOUD_TARGET_SEALED: target provider cannot change' >&2; return 44; }
    if [[ "$define_only" == 0 && "$apply_define" == 0 && "$start_vm" == 0 ]]; then start_vm=1; fi
    local handoff_result
    if handoff_result="$(v2k_cloud_target_cutover "$V2K_MANIFEST" "$define_only" "$apply_define" "$start_vm" "$cloud_endpoint" "$cloud_api_key" "$cloud_secret_key" "$cloud_cred_file")"; then
      if jq -e ".complete != false" <<<"$handoff_result" >/dev/null; then v2k_manifest_phase_done "$V2K_MANIFEST" cutover; fi
      v2k_json_or_text_ok cutover "$handoff_result" 'Mold deployment reconciled without source sync.'
      return 0
    else return $?; fi
  fi

  v2k_guest_config_configure "$V2K_MANIFEST" || return $?
  # -------------------------------------------------------------------
  # Auto WinPE policy:
  # - If source VM is NOT Windows, skip WinPE unless explicitly forced by CLI.
  # - If WinPE is skipped and caller did not explicitly set --start,
  #   auto-start the VM (unless --define-only).
  # -------------------------------------------------------------------
  local is_windows=0 guest_class="unknown"
  local guest_family guest_id
  guest_family="$(jq -r '.source.vm.guestFamily // empty' "${V2K_MANIFEST}" 2>/dev/null || true)"
  guest_id="$(jq -r '.source.vm.guestId // .source.vm.guest_id // empty' "${V2K_MANIFEST}" 2>/dev/null || true)"

  # Windows heuristics based on govc inventory fields.
  if v2k_manifest_is_windows "${V2K_MANIFEST}"; then
    is_windows=1
    guest_class="windows"
  elif v2k_is_linux_guest; then
    guest_class="linux"
  fi

  if [[ "${winpe_cli_set}" -eq 0 && "${is_windows}" -eq 0 ]]; then
    # non-Windows: default skip
    winpe_bootstrap=0
    v2k_event INFO "cutover" "" "winpe_auto_skip_non_windows" \
      "{\"guestFamily\":\"${guest_family}\",\"guestId\":\"${guest_id}\"}"
  fi

  # If WinPE is skipped, auto-start only for the default cutover policy.
  if [[ "${winpe_bootstrap}" -eq 0 && "${define_only}" -eq 0 && "${apply_define}" -eq 0 && "${start_cli_set}" -eq 0 ]]; then
    start_vm=1
    v2k_event INFO "cutover" "" "auto_start_enabled" "{}"
  fi

  # safety validation
  case "${winpe_bootstrap}" in
    0|1) ;;
    *) echo "Invalid winpe_bootstrap value: ${winpe_bootstrap}" >&2; exit 2;;
  esac

  # Resolve and hash boot media before shutting down the VMware source. A
  # missing/stale package link must never be discovered only after final sync.
  unset V2K_WINPE_PREFLIGHT_PATH V2K_WINPE_PREFLIGHT_SHA256
  unset V2K_VIRTIO_PREFLIGHT_PATH V2K_VIRTIO_PREFLIGHT_SHA256
  if [[ "${winpe_bootstrap}" -eq 1 ]]; then
    local winpe_preflight_path="" winpe_preflight_sha=""
    local virtio_preflight_path="" virtio_preflight_sha=""
    local winpe_preflight_code=0 winpe_preflight_reason=""

    if ! winpe_preflight_path="$(v2k_resolve_winpe_iso "${winpe_iso}")"; then
      v2k_event ERROR "cutover" "" "winpe_assets_preflight_failed" \
        "$(jq -nc --arg requested "${winpe_iso:-auto}" \
          '{asset:"winpe",requested:$requested,code:71,shutdown_started:false}')"
      echo "WinPE ISO preflight failed before VMware shutdown. requested=${winpe_iso:-auto}" >&2
      winpe_preflight_code=71
      winpe_preflight_reason="winpe_iso_unavailable"
    elif ! virtio_preflight_path="$(v2k_resolve_virtio_iso "${virtio_iso}")"; then
      v2k_event ERROR "cutover" "" "winpe_assets_preflight_failed" \
        "$(jq -nc --arg requested "${virtio_iso:-auto}" \
          '{asset:"virtio",requested:$requested,code:72,shutdown_started:false}')"
      echo "VirtIO ISO preflight failed before VMware shutdown. requested=${virtio_iso:-auto}" >&2
      winpe_preflight_code=72
      winpe_preflight_reason="virtio_iso_unavailable"
    else
      winpe_preflight_sha="$(sha256sum -- "${winpe_preflight_path}" | awk '{print $1}')"
      virtio_preflight_sha="$(sha256sum -- "${virtio_preflight_path}" | awk '{print $1}')"
      if [[ ! "${winpe_preflight_sha}" =~ ^[0-9a-fA-F]{64}$ \
          || ! "${virtio_preflight_sha}" =~ ^[0-9a-fA-F]{64}$ ]]; then
        v2k_event ERROR "cutover" "" "winpe_assets_preflight_failed" \
          '{"asset":"checksum","code":73,"shutdown_started":false}'
        echo "WinPE/VirtIO ISO checksum preflight failed before VMware shutdown." >&2
        winpe_preflight_code=73
        winpe_preflight_reason="winpe_asset_checksum_failed"
      fi
    fi

    if [[ "${winpe_preflight_code}" -ne 0 ]]; then
      if [[ "${target_provider}" == "ablestack-cloud" ]]; then
        v2k_select_bootstrap_fallback \
          "${V2K_MANIFEST}" "winpe_preflight" "${winpe_preflight_code}" \
          "${winpe_preflight_reason}" "${bootstrap_fallback}" || exit 74
        winpe_bootstrap=0
        start_vm=0
      else
        exit "${winpe_preflight_code}"
      fi
    else
      winpe_iso="${winpe_preflight_path}"
      virtio_iso="${virtio_preflight_path}"
      export V2K_WINPE_PREFLIGHT_PATH="${winpe_preflight_path}"
      export V2K_WINPE_PREFLIGHT_SHA256="${winpe_preflight_sha}"
      export V2K_VIRTIO_PREFLIGHT_PATH="${virtio_preflight_path}"
      export V2K_VIRTIO_PREFLIGHT_SHA256="${virtio_preflight_sha}"
      v2k_event INFO "cutover" "" "winpe_assets_preflight_done" \
        "$(jq -nc \
          --arg winpe_path "${winpe_preflight_path}" \
          --arg winpe_sha256 "${winpe_preflight_sha}" \
          --arg virtio_path "${virtio_preflight_path}" \
          --arg virtio_sha256 "${virtio_preflight_sha}" \
          '{winpe:{path:$winpe_path,sha256:$winpe_sha256},virtio:{path:$virtio_path,sha256:$virtio_sha256},shutdown_started:false}')"
    fi
  fi

  export V2K_FORCE_CLEANUP="${force_cleanup}"
  v2k_maybe_force_cleanup

  # Default: carry over vCPU/Memory from VMware (manifest), unless explicitly overridden by CLI.
  if [[ "${vcpu_set}" -eq 0 ]]; then
    local mv_cpu
    mv_cpu="$(jq -r '.source.vm.cpu // empty' "${V2K_MANIFEST}" 2>/dev/null || true)"
    if [[ -n "${mv_cpu}" && "${mv_cpu}" != "null" && "${mv_cpu}" =~ ^[0-9]+$ && "${mv_cpu}" -gt 0 ]]; then
      vcpu="${mv_cpu}"
    fi
  fi
  if [[ "${memory_set}" -eq 0 ]]; then
    local mv_mem
    mv_mem="$(jq -r '.source.vm.memory_mb // empty' "${V2K_MANIFEST}" 2>/dev/null || true)"
    if [[ -n "${mv_mem}" && "${mv_mem}" != "null" && "${mv_mem}" =~ ^[0-9]+$ && "${mv_mem}" -gt 0 ]]; then
      memory="${mv_mem}"
    fi
  fi

  if ! v2k_guest_config_source_copy_frozen "$V2K_MANIFEST" &&
     ! v2k_registration_copy_frozen "$V2K_MANIFEST"; then
  v2k_guest_config_preflight_manifest "$V2K_MANIFEST" "$cloud_endpoint" "$cloud_api_key" "$cloud_secret_key" "$cloud_cred_file" || return $?
  v2k_guest_config_collect "$V2K_MANIFEST" || return $?
  v2k_guest_config_preflight_manifest "$V2K_MANIFEST" "${cloud_endpoint:-}" "${cloud_api_key:-}" "${cloud_secret_key:-}" "${cloud_cred_file:-}" || return $?
  # As approved: default flow is shutdown -> final snapshot -> final sync
  v2k_event INFO "cutover" "" "phase_start" "{\"shutdown\":\"${shutdown}\"}"

  local _ts _rc
  case "$shutdown" in
    keep-source) ;;
    manual)
      echo "Cutover requires VM to be shutdown on VMware side. Confirm shutdown before proceeding." >&2
      ;;
    guest)
      # Best-effort guest shutdown; fallback to hard poweroff if not supported/failed.
      _ts="$(v2k_now_ms)"
      v2k_step_start "cutover" "shutdown_guest" "{}"
      if v2k_vmware_vm_shutdown_guest_best_effort "${V2K_MANIFEST}"; then
        if ! v2k_vmware_vm_wait_poweroff "${V2K_MANIFEST}" "${shutdown_timeout}"; then
          v2k_event WARN "cutover" "" "shutdown_guest_timeout_fallback_poweroff" "{\"timeout\":${shutdown_timeout}}"
          v2k_vmware_vm_poweroff "${V2K_MANIFEST}" "${shutdown_force}" "${shutdown_timeout}" \
            || { echo "Failed to power off VM via govc (guest+fallback)." >&2; exit 50; }
        fi
      else
        v2k_event WARN "cutover" "" "shutdown_guest_unsupported_fallback_poweroff" "{}"
        v2k_vmware_vm_poweroff "${V2K_MANIFEST}" "${shutdown_force}" "${shutdown_timeout}" \
          || { echo "Failed to power off VM via govc." >&2; exit 50; }
      fi
      v2k_step_done "cutover" "shutdown_guest" "${_ts}" 0 "{}"
      ;;
    poweroff)
      _ts="$(v2k_now_ms)"
      v2k_step_start "cutover" "shutdown_poweroff" "{\"force\":${shutdown_force},\"timeout\":${shutdown_timeout}}"
      v2k_vmware_vm_poweroff "${V2K_MANIFEST}" "${shutdown_force}" "${shutdown_timeout}" \
        || { echo "Failed to power off VM via govc." >&2; exit 50; }
      v2k_step_done "cutover" "shutdown_poweroff" "${_ts}" 0 "{}"
      ;;
    *)
      echo "Invalid --shutdown value: ${shutdown} (allowed: manual|guest|poweroff)" >&2
      exit 2
      ;;
  esac

  # ---------------------------
  # final snapshot (observable)
  # ---------------------------
  local name="migr-final-$(date +%Y%m%d-%H%M%S)"
  if [[ "$shutdown" == keep-source ]]; then
    v2k_keep_source_final_snapshot "$V2K_MANIFEST" || return $?
    name="$(jq -r '.runtime.keep_source_snapshot.name' "$V2K_MANIFEST")"
    v2k_manifest_phase_done "$V2K_MANIFEST" final_snapshot || return $?
  else
    _ts="$(v2k_now_ms)"
    v2k_step_start "cutover" "final_snapshot" "{\"name\":\"${name}\"}"
    if v2k_vmware_snapshot_create "${V2K_MANIFEST}" "final" "${name}"; then
      v2k_manifest_snapshot_set "${V2K_MANIFEST}" "final" "${name}"
      # status visibility: record snapshot completion under cutover flow
      v2k_manifest_phase_done "${V2K_MANIFEST}" "final_snapshot" || true
      v2k_step_done "cutover" "final_snapshot" "${_ts}" 0 "{\"name\":\"${name}\"}"
    else
      v2k_step_fail "cutover" "final_snapshot" "${_ts}" 60 "{\"name\":\"${name}\"}"
      echo "Final snapshot failed." >&2
      exit 60
    fi
  fi

  # ---------------------------
  # final sync (observable)
  # ---------------------------
  _ts="$(v2k_now_ms)"
  v2k_step_start "cutover" "final_sync" "{\"jobs\":1,\"coalesce_gap\":$((64*1024)),\"chunk\":$((4*1024*1024))}"
  if v2k_transfer_patch_all "${V2K_MANIFEST}" "final" 1 $((64*1024)) $((4*1024*1024)); then
    v2k_manifest_phase_done "$V2K_MANIFEST" final_sync || return $?
    v2k_step_done "cutover" "final_sync" "${_ts}" 0 "{}"
  else
    _rc=$?
    v2k_step_fail "cutover" "final_sync" "${_ts}" "${_rc}" "{}"
    # persist to manifest for status visibility
    v2k_manifest_append_sync_issue "final" "${_rc}" "final_sync_failed" \
      "{\"action\":\"abort_cutover\",\"note\":\"final patch transfer failed\"}" \
      || true
    echo "Final sync failed. rc=${_rc}" >&2
    exit "${_rc}"
  fi

  else
    v2k_event INFO cutover '' guest_config_resume_frozen_copy '{}'
  fi

  # Cloud targets also need the Linux storage bootstrap before import/deploy.
  # Without this, VMware-origin Rocky/RHEL guests can boot into dracut initqueue
  # because the active initramfs only contains VMware storage drivers.
  if [[ "${target_provider}" == "ablestack-cloud" ]] && v2k_is_linux_guest; then
    local do_cloud_linux_bootstrap=0
    if [[ "${linux_bootstrap}" -eq 1 ]]; then
      do_cloud_linux_bootstrap=1
    elif [[ "${linux_bootstrap}" -eq 0 ]]; then
      do_cloud_linux_bootstrap=0
    else
      if v2k_linux_bootstrap_enabled_default; then
        do_cloud_linux_bootstrap=1
      fi
    fi

    if [[ "$do_cloud_linux_bootstrap" == 1 ]] && v2k_guest_config_registration_only "$V2K_MANIFEST" &&
       jq -e '.target.storage.type=="rbd"' "$V2K_MANIFEST" >/dev/null; then
      # Prepare storage drivers in an isolated appliance without staging guest configuration.
      v2k_guest_config_require_unmanaged_rbd "$V2K_MANIFEST" || return $?
      v2k_guest_config_python guest_configuration_prepare.py prepare-registration-boot --manifest "$V2K_MANIFEST" >/dev/null || return $?
      v2k_cloud_record_boot_readiness_ready "$V2K_MANIFEST" linux rbd-krbd-appliance || return $?
    elif [[ "$do_cloud_linux_bootstrap" == 1 ]] && jq -e '.target.storage.type=="rbd" and .target.guest_config_policy=="preserve"' "$V2K_MANIFEST" >/dev/null; then
      # The private KRBD appliance prepares and verifies every boot image below.
      # Never activate an RBD guest's volume group in the worker host namespace.
      v2k_event INFO cutover '' cloud_linux_bootstrap_deferred_to_krbd_appliance '{}'
    elif [[ "${do_cloud_linux_bootstrap}" -eq 1 ]]; then
      v2k_event INFO "cutover" "" "cloud_linux_bootstrap_requested" "{}"
      if [[ "${V2K_JSON_OUT:-0}" -ne 1 ]]; then
        echo "[v2k] Cloud Linux bootstrap(initramfs) requested (guestFamily=linuxGuest)"
      fi
      if v2k_linux_bootstrap_initramfs "${V2K_MANIFEST}"; then
        v2k_event INFO "cutover" "" "cloud_linux_bootstrap_done" "{}"
        v2k_cloud_record_boot_readiness_ready \
          "${V2K_MANIFEST}" "linux" "linux-initramfs" || exit 74
        if [[ "${V2K_JSON_OUT:-0}" -ne 1 ]]; then
          echo "[v2k] Cloud Linux bootstrap(initramfs) done (guestFamily=linuxGuest)"
        fi
      else
        local rc=$?
        v2k_event ERROR "cutover" "" "cloud_linux_bootstrap_failed" "{\"code\":${rc}}"
        if [[ "${V2K_JSON_OUT:-0}" -ne 1 ]]; then
          echo "[v2k] Cloud Linux bootstrap(initramfs) failed (guestFamily=linuxGuest)"
        fi
        if ! v2k_select_bootstrap_fallback "${V2K_MANIFEST}" "linux_bootstrap" "${rc}" "Cloud Linux bootstrap(initramfs) failed" "${bootstrap_fallback}"; then
          echo "Cloud Linux bootstrap (initramfs rebuild) failed. code=${rc}" >&2
          exit 74
        fi
        start_vm=0
      fi
    else
      v2k_event INFO "cutover" "" "cloud_linux_bootstrap_skipped" "{\"reason\":\"cli_or_policy\"}"
      if ! jq -e '.runtime.bootstrap_fallback.enabled == true' "${V2K_MANIFEST}" >/dev/null 2>&1; then
        v2k_select_bootstrap_fallback \
          "${V2K_MANIFEST}" "linux_bootstrap" 0 \
          "Cloud Linux bootstrap was skipped" "${bootstrap_fallback}" || exit 74
      fi
      start_vm=0
    fi
  fi

  if [[ "${target_provider}" == "ablestack-cloud" && "${is_windows}" -eq 1 && "${winpe_bootstrap}" -eq 1 ]]; then
    if [[ "${V2K_JSON_OUT:-0}" -ne 1 ]]; then
      echo "[v2k] Cloud Windows WinPE bootstrap requested (guestFamily=windowsGuest)"
    fi
    if v2k_cloud_windows_winpe_bootstrap "${winpe_iso}" "${virtio_iso}" "${winpe_timeout}"; then
      v2k_event INFO "cutover" "" "cloud_winpe_bootstrap_done" "{}"
      v2k_cloud_record_boot_readiness_ready \
        "${V2K_MANIFEST}" "windows" "winpe" || exit 74
      if [[ "${V2K_JSON_OUT:-0}" -ne 1 ]]; then
        echo "[v2k] Cloud Windows WinPE bootstrap done (guestFamily=windowsGuest)"
      fi
    else
      local rc=$?
      v2k_event ERROR "cutover" "" "cloud_winpe_bootstrap_failed" "{\"code\":${rc}}"
      if ! v2k_select_bootstrap_fallback "${V2K_MANIFEST}" "winpe_bootstrap" "${rc}" "Cloud Windows WinPE bootstrap failed" "${bootstrap_fallback}"; then
        echo "Cloud Windows WinPE bootstrap failed. code=${rc}" >&2
        exit "${rc}"
      fi
      start_vm=0
    fi
  fi

  if [[ "${target_provider}" == "ablestack-cloud" && "${guest_class}" == "windows" && "${winpe_bootstrap}" -eq 0 ]]; then
    if ! jq -e '.runtime.bootstrap_fallback.enabled == true' "${V2K_MANIFEST}" >/dev/null 2>&1; then
      v2k_select_bootstrap_fallback \
        "${V2K_MANIFEST}" "winpe_bootstrap" 0 \
        "Cloud Windows WinPE bootstrap was skipped" "${bootstrap_fallback}" || exit 74
    fi
    start_vm=0
  fi

  if [[ "${target_provider}" == "ablestack-cloud" && "${guest_class}" == "unknown" ]]; then
    v2k_select_bootstrap_fallback \
      "${V2K_MANIFEST}" "guest_classification" 0 \
      "Guest OS could not be classified for boot preparation" "${bootstrap_fallback}" || exit 74
    start_vm=0
  fi

  v2k_guest_config_stage "$V2K_MANIFEST" || return $?
  if jq -e '.target.storage.type=="rbd" and .target.guest_config_policy=="preserve" and .source.guest_configuration.os=="linux" and .runtime.guest_configuration.boot_preparation.status=="VERIFIED"' "$V2K_MANIFEST" >/dev/null; then
    v2k_cloud_record_boot_readiness_ready "$V2K_MANIFEST" linux rbd-krbd-appliance || return $?
  fi

  if [[ "${target_provider}" == "ablestack-cloud" ]]; then
    local cloud_result cloud_error_file cloud_rc cloud_error_text cloud_error_json
    cloud_error_file="$(mktemp)"
    if cloud_result="$(v2k_cloud_target_cutover "${V2K_MANIFEST}" "${define_only}" "${apply_define}" "${start_vm}" "${cloud_endpoint}" "${cloud_api_key}" "${cloud_secret_key}" "${cloud_cred_file}" 2>"${cloud_error_file}")"; then
      rm -f "${cloud_error_file}"
    else
      cloud_rc=$?
      cloud_error_text="$(cat "${cloud_error_file}")"
      [[ -n "${cloud_error_text}" ]] && printf '%s\n' "${cloud_error_text}" >&2
      cloud_error_json="$(jq -nc --arg error "${cloud_error_text}" '{error:$error}')"
      v2k_event ERROR "cutover" "" "cloud_target_cutover_failed" "${cloud_error_json}"
      rm -f "${cloud_error_file}"
      return "${cloud_rc}"
    fi
    v2k_event INFO "cutover" "" "cloud_target_cutover" "${cloud_result}"
    if [[ "${define_only}" -eq 1 || "${apply_define}" -eq 1 || "${start_vm}" -eq 1 ]] && jq -e ".complete != false" <<<"$cloud_result" >/dev/null; then
      v2k_manifest_phase_done "${V2K_MANIFEST}" "cutover"
    fi
    v2k_json_or_text_ok "cutover" "${cloud_result}" "Cloud cutover completed: $(jq -r '.vm_id // .provider' <<<"${cloud_result}")"
    sleep 3
    return 0
  fi

  # ------------------------------------------------------------
  # Linux virtio/initramfs bootstrap (Method B)
  # - Host mounts target disk0 and rebuilds initramfs in chroot.
  # - Runs after final sync and before libvirt define/start.
  # ------------------------------------------------------------
  if v2k_is_linux_guest; then
    local do_linux_bootstrap=0
    if [[ "${linux_bootstrap}" -eq 1 ]]; then
      do_linux_bootstrap=1
    elif [[ "${linux_bootstrap}" -eq 0 ]]; then
      do_linux_bootstrap=0
    else
      # auto
      if v2k_linux_bootstrap_enabled_default; then
        do_linux_bootstrap=1
      fi
    fi

    if [[ "${do_linux_bootstrap}" -eq 1 ]]; then
      v2k_event INFO "cutover" "" "linux_bootstrap_requested" "{}"
      if [[ "${V2K_JSON_OUT:-0}" -ne 1 ]]; then
        echo "[v2k] Linux bootstrap(initramfs) requested (guestFamily=linuxGuest)"
      fi
      if v2k_linux_bootstrap_initramfs "${V2K_MANIFEST}"; then
        v2k_event INFO "cutover" "" "linux_bootstrap_done" "{}"
        if [[ "${V2K_JSON_OUT:-0}" -ne 1 ]]; then
          echo "[v2k] Linux bootstrap(initramfs) done (guestFamily=linuxGuest)"
        fi
      else
        local rc=$?
        v2k_event ERROR "cutover" "" "linux_bootstrap_failed" "{\"code\":${rc}}"
        if [[ "${V2K_JSON_OUT:-0}" -ne 1 ]]; then
          echo "[v2k] Linux bootstrap(initramfs) failed (guestFamily=linuxGuest)"
        fi
        if ! v2k_select_bootstrap_fallback "${V2K_MANIFEST}" "linux_bootstrap" "${rc}" "Linux bootstrap(initramfs) failed" "${bootstrap_fallback}"; then
          echo "Linux bootstrap (initramfs rebuild) failed. code=${rc}" >&2
          exit 74
        fi
      fi
    else
      v2k_event INFO "cutover" "" "linux_bootstrap_skipped" "{\"reason\":\"cli_or_policy\"}"
      if [[ "${V2K_JSON_OUT:-0}" -ne 1 ]]; then
        echo "[v2k] Linux bootstrap(initramfs) skipped (guestFamily=linuxGuest)"
      fi
    fi
  else
    v2k_event INFO "cutover" "" "linux_bootstrap_bypassed_non_linux" "{}"
  fi

  # libvirt define
  if [[ "${define_only}" -eq 1 || "${start_vm}" -eq 1 || "${winpe_bootstrap}" -eq 1 ]]; then
    if ! v2k_cutover_prepare_rbd_mappings "${V2K_MANIFEST}"; then
      echo "Failed to prepare persistent RBD mappings for cutover." >&2
      exit 66
    fi
    _ts="$(v2k_now_ms)"
    v2k_step_start "cutover" "libvirt_define" "{\"define_only\":${define_only},\"start\":${start_vm},\"winpe\":${winpe_bootstrap}}"
    local xml_path
    if [[ -n "${bridge}" ]]; then
      xml_path="$(v2k_target_generate_libvirt_xml "${V2K_MANIFEST}" \
        --vcpu "${vcpu}" --memory "${memory}" \
        --bridge "${bridge}" $( [[ -n "${vlan}" ]] && echo --vlan "${vlan}" ) \
      )"
    else
      xml_path="$(v2k_target_generate_libvirt_xml "${V2K_MANIFEST}" \
        --vcpu "${vcpu}" --memory "${memory}" \
        --network "${network}" \
      )"
    fi

    if v2k_target_define_libvirt "${xml_path}"; then
      v2k_step_done "cutover" "libvirt_define" "${_ts}" 0 "{\"xml_path\":\"${xml_path}\"}"
    else
      _rc=$?
      v2k_step_fail "cutover" "libvirt_define" "${_ts}" "${_rc}" "{\"xml_path\":\"${xml_path}\"}"
      echo "libvirt define failed. rc=${_rc}" >&2
      exit 65
    fi
  fi

  # Hard guard: non-Windows guests must never enter WinPE path
  if [[ "${winpe_bootstrap}" -eq 0 ]]; then
    v2k_event INFO "cutover" "" "winpe_path_bypassed" \
      "{\"reason\":\"non_windows_or_cli\"}"
  fi

  # Optional: WinPE bootstrap phase (driver injection) before first Windows boot
  if [[ "${winpe_bootstrap}" -eq 1 ]]; then
    local vm
    vm="$(jq -r '.target.libvirt.name' "${V2K_MANIFEST}")"
    if v2k_windows_winpe_bootstrap_libvirt "${V2K_MANIFEST}" "${vm}" "${winpe_iso}" "${virtio_iso}" "${winpe_timeout}" 0; then
      :
    else
      local rc=$?
      v2k_event ERROR "cutover" "" "libvirt_winpe_bootstrap_failed" "{\"code\":${rc}}"
      if v2k_select_bootstrap_fallback "${V2K_MANIFEST}" "winpe_bootstrap" "${rc}" "Windows WinPE bootstrap failed" "${bootstrap_fallback}"; then
        if ! v2k_libvirt_redefine_with_bootstrap_fallback "${V2K_MANIFEST}" "${vcpu}" "${memory}" "${bridge}" "${vlan}" "${network}"; then
          echo "libvirt redefine with SATA fallback failed." >&2
          exit 65
        fi
      else
        echo "Windows WinPE bootstrap failed. code=${rc}" >&2
        exit "${rc}"
      fi
    fi
  fi

  # WinPE may trigger host-side auto-unmap on guest shutdown. Re-prepare persistent RBD maps before the final boot.
  if [[ "${winpe_bootstrap}" -eq 1 ]]; then
    if ! v2k_cutover_prepare_rbd_mappings "${V2K_MANIFEST}"; then
      echo "Failed to re-prepare persistent RBD mappings after WinPE shutdown." >&2
      exit 67
    fi
  fi

  # Start VM after WinPE bootstrap (or immediately if WinPE skipped)
  if [[ "${start_vm}" -eq 1 ]]; then
    v2k_target_start_vm "${V2K_MANIFEST}"
  fi

  v2k_manifest_phase_done "${V2K_MANIFEST}" "cutover"
  v2k_event INFO "cutover" "" "phase_done" "{}"
  v2k_json_or_text_ok "cutover" "{}" "Cutover done (final snapshot + final sync)."

  # Give vCenter a brief moment to settle before cleanup begins.
  sleep 3
}

# cleanup policy (engine-level contract):
# - stop run-scoped helper processes (nbdkit/qemu-nbd) best-effort
# - detach loop devices that reference workdir files
# - unmount leftover /tmp/v2k_* mountpoints (lazy, best-effort)
# - purge workdir-local temp artifacts (*.pid/*.sock/*.lock/*.tmp)
# - then call transfer-layer cleanup (v2k_transfer_cleanup)
# - optionally remove VMware migr-* snapshots
# - optionally remove workdir
v2k_cmd_cleanup() {
  v2k_require_manifest
  v2k_load_runtime_flags_from_manifest
  v2k_restore_runtime_env_from_workdir
  local keep_snapshots=0 keep_workdir=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --keep-snapshots) keep_snapshots=1; shift 1;;
      --keep-workdir) keep_workdir=1; shift 1;;
      *) echo "Unknown option: $1" >&2; exit 2;;
    esac
  done
  if jq -e '.runtime.cloud.inspection_required == true or .runtime.cloud.checkpoint.inspection_required == true' \
      "${V2K_MANIFEST}" >/dev/null 2>&1; then
    keep_snapshots=1
    keep_workdir=1
    v2k_event WARN "cleanup" "" "cleanup_blocked_for_cloud_inspection" \
      '{"keep_snapshots":true,"keep_workdir":true,"reason":"cloud target requires engineer inspection"}' || true
  fi
  v2k_event INFO "cleanup" "" "phase_start" "{\"keep_snapshots\":${keep_snapshots},\"keep_workdir\":${keep_workdir}}"

  # Image-oriented cleanup is closed after Mold may have taken ownership.
  if v2k_cloud_handoff_started "$V2K_MANIFEST"; then
    keep_workdir=1
    v2k_event INFO cleanup "" managed_target_cleanup_skip '{"keep_workdir":true}' || true
  else
    v2k_force_cleanup_run "${V2K_RUN_ID:-}" || true
    v2k_transfer_cleanup || true
  fi
  if [[ "${keep_snapshots}" -eq 0 ]]; then
    # After final cutover: remove ONLY migration snapshots (name contains "migr-").
    # Default: enabled. To disable: export V2K_PURGE_MIGR_SNAPSHOTS=0
    : "${V2K_PURGE_MIGR_SNAPSHOTS:=1}"
    if [[ "${V2K_PURGE_MIGR_SNAPSHOTS}" == "1" ]]; then
      local pattern=migr- prefix_only=0
      if v2k_registration_keep_source_power "$V2K_MANIFEST"; then
        pattern="$(v2k_vmware_keep_source_snapshot_prefix "$V2K_MANIFEST")" || return $?
        prefix_only=1
      fi
      v2k_event INFO "cleanup" "" "vmware_snapshot_remove_migr_start" "{\"pattern\":\"$pattern\"}"
      if v2k_vmware_snapshot_remove_migr "$V2K_MANIFEST" "$pattern" "$prefix_only"; then
        v2k_event INFO "cleanup" "" "vmware_snapshot_remove_migr_done" "{\"pattern\":\"$pattern\"}"
      else
        v2k_event WARN "cleanup" "" "vmware_snapshot_remove_migr_failed" "{\"pattern\":\"$pattern\"}"
      fi
    fi
    v2k_vmware_snapshot_cleanup "${V2K_MANIFEST}"
  fi
  if [[ "${keep_workdir}" -eq 0 ]]; then
    rm -rf "${V2K_WORKDIR}"
  fi
  v2k_event INFO "cleanup" "" "phase_done" "{}"
  v2k_json_or_text_ok "cleanup" "{}" "Cleanup done."
}

v2k_cmd_status() {
  v2k_require_manifest
  v2k_load_runtime_flags_from_manifest
  v2k_restore_runtime_env_from_workdir
  local summary
  summary="$(v2k_manifest_status_summary "${V2K_MANIFEST}" "${V2K_EVENTS_LOG:-}")"
  v2k_json_or_text_ok "status" "${summary}" "${summary}"
}

v2k_json_or_text_ok() {
  local phase="$1"
  local json_payload="$2"
  local text="$3"
  if [[ "${V2K_JSON_OUT:-0}" -eq 1 ]]; then
    printf '{"ok":true,"phase":"%s","run_id":"%s","workdir":"%s","manifest":"%s","summary":%s}\n' \
      "${phase}" "${V2K_RUN_ID:-}" "${V2K_WORKDIR:-}" "${V2K_MANIFEST:-}" "${json_payload}"
  else
    echo "${text}"
  fi
}
