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
set -euo pipefail
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/runtime_credentials.sh"
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/cloud_handoff.sh"

V2K_ROOT_DIR="${V2K_ROOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
V2K_LIB_DIR="${V2K_LIB_DIR:-${V2K_ROOT_DIR}/lib/v2k}"
if [[ ! -f "${V2K_LIB_DIR}/logging.sh" ]]; then
  V2K_ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
  V2K_LIB_DIR="${V2K_ROOT_DIR}/lib/ablestack-qemu-exec-tools/v2k"
fi
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/logging.sh"
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/compat.sh"
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/manifest.sh"
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/vmware_govc.sh"
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/nbd_utils.sh"
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/v2k_target_device.sh"

V2K_PY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

v2k_require_patch_deps() {
  : "${VDDK_LIBDIR:?missing VDDK_LIBDIR}"
  local nbdkit_bin
  nbdkit_bin="$(v2k_compat_nbdkit_bin)"
  [[ -x "${nbdkit_bin}" ]]
  command -v nbd-client >/dev/null
  command -v qemu-nbd >/dev/null
  v2k_has_python_bin
  v2k_has_govc_bin
}

v2k_validate_cbt_coverage() {
  # Usage: v2k_validate_cbt_coverage <areas-json> <expected-size-bytes>
  # A changeId may advance only when the helper proves contiguous coverage
  # from byte zero through the complete source disk.
  local areas_json="$1" expected_size="${2:-0}"
  jq -e --argjson expected_size "${expected_size}" '
    (.coverage // null) as $coverage
    | ($coverage != null)
      and (($coverage.complete // false) == true)
      and (($coverage.start_offset | tonumber) == 0)
      and (($coverage.end_offset | tonumber) > 0)
      and (($coverage.end_offset | tonumber) == ($coverage.disk_capacity | tonumber))
      and (
        ($expected_size <= 0)
        or (($coverage.disk_capacity | tonumber) == $expected_size)
      )
      and (
        (($coverage.mode // "") == "baseline" and ($coverage.pages | tonumber) == 0)
        or (($coverage.mode // "") == "delta" and ($coverage.pages | tonumber) > 0)
      )
  ' <<<"${areas_json}" >/dev/null 2>&1
}



v2k_transfer_patch_all() {
  local manifest="$1" which="$2" jobs="$3" coalesce_gap="$4" chunk="$5"
  v2k_cloud_require_unmanaged_target "$manifest" || return $?
  local count
  count="$(jq -r '.disks|length' "${manifest}")"

  mkdir -p /tmp
  v2k_load_vddk_cred_from_manifest "${manifest}"

  local passfile="/dev/null"

  local server
  # vCenter 중심: vddk.server -> vcenter(host) -> esxi_host
  server="$(jq -r '.source.vddk.server // empty' "${manifest}" 2>/dev/null || true)"
  if [[ -z "${server}" || "${server}" == "null" ]]; then
    server="$(jq -r '.source.vcenter // empty' "${manifest}" 2>/dev/null \
      | sed -E 's#^[a-zA-Z]+://##; s#/.*$##; s#^.*@##; s#:[0-9]+$##' || true)"
  fi
  if [[ -z "${server}" || "${server}" == "null" ]]; then
    server="$(v2k_vmware_require_esxi_host "${manifest}")"
  fi

  local thumbprint="${THUMBPRINT:-}"
  if [[ -z "${thumbprint}" ]]; then
    thumbprint="$(jq -r '.source.vddk.thumbprint // empty' "${manifest}" 2>/dev/null || true)"
  fi
  if [[ -z "${thumbprint}" ]]; then
    thumbprint="$(v2k_vmware_get_thumbprint "${server}")"
  fi

  local vm_moref
  vm_moref="$(v2k_vmware_get_vm_moref "${manifest}")"

  local snap_name
  snap_name="$(jq -r ".disks[0].snapshots.${which}.name" "${manifest}")"
  [[ -n "${snap_name}" && "${snap_name}" != "null" ]] || {
    echo "Snapshot name missing for ${which}. Run: snapshot ${which}" >&2
    exit 30
  }

  local snap_moref
  snap_moref="$(v2k_vmware_snapshot_moref_by_name "${manifest}" "${snap_name}")"
  [[ -n "${snap_moref}" && "${snap_moref}" != "null" ]] || {
    echo "Failed to resolve snapshot moref for name=${snap_name}" >&2
    exit 30
  }

  if [[ "$which" == final ]] && v2k_registration_keep_source_power "$manifest" &&
     ! jq -e --arg name "$snap_name" --arg ref "$snap_moref" '
        .runtime.keep_source_snapshot == (.runtime.keep_source_snapshot | .name=$name | .ref=$ref)
      ' "$manifest" >/dev/null; then
    echo 'The VMware source snapshot no longer matches the recorded final copy point.' >&2
    return 30
  fi

  v2k_require_patch_deps

  # Optional: aggressively cleanup leftover processes from the same run-id
  if [[ "${V2K_FORCE_CLEANUP:-0}" == "1" ]]; then
    v2k_force_cleanup_run "${V2K_RUN_ID:-}" || true
  fi

  local i
  for ((i=0;i<count;i++)); do
    v2k_transfer_patch_one "$manifest" "$which" "$i" "$server" "$thumbprint" "$vm_moref" "$snap_name" "$snap_moref" "$coalesce_gap" "$chunk" "$passfile" || return $?
  done
}

v2k_transfer_patch_one() {
  local manifest="$1" which="$2" idx="$3" server="$4" thumbprint="$5" vm_moref="$6" snap_name="$7" snap_moref="$8" coalesce_gap="$9" chunk="${10}" passfile="${11}"
  v2k_cloud_require_unmanaged_target "$manifest" || return $?
  (
    set -euo pipefail

    local disk_id device_key vmdk_path target_path
    disk_id="$(jq -r ".disks[$idx].disk_id" "${manifest}")"
    device_key="$(jq -r ".disks[$idx].device_key // empty" "${manifest}")"
    vmdk_path="$(jq -r ".disks[$idx].vmdk.path" "${manifest}")"  # fallback/reference only
    target_path="$(jq -r ".disks[$idx].transfer.target_path" "${manifest}")"

    local size_bytes
    size_bytes="$(jq -r ".disks[$idx].size_bytes // 0" "${manifest}")"    

    local fmt st kind
    fmt="$(jq -r '.target.format // "qcow2"' "${manifest}")"
    st="$(jq -r '.target.storage.type // "file"' "${manifest}")"
    if [[ "${st}" == "file" && "${fmt}" == "qcow2" ]]; then kind="file-qcow2"
    elif [[ "${st}" == "file" && "${fmt}" == "raw" ]]; then kind="file-raw"
    elif [[ "${st}" == "block" ]]; then kind="block-device"
    elif [[ "${st}" == "rbd" ]]; then kind="rbd"
    else echo "Unsupported target: storage=${st} format=${fmt}" >&2; exit 31; fi

    v2k_event INFO "sync.${which}" "${disk_id}" "disk_start" "{\"snapshot\":\"${snap_name}\",\"vmdk\":\"${vmdk_path}\",\"target\":\"${target_path}\"}"

    if [[ "${V2K_DRY_RUN:-0}" -eq 1 ]]; then
      v2k_event INFO "sync.${which}" "${disk_id}" "dry_run" "{}"
      v2k_manifest_inc_incr_seq "${manifest}" "${idx}"
      return 0
    fi

    # ---- resources we must cleanup even on failure ----
    local src_dev="" dst_dev="" sock="" pidfile="" nbdlog="" target_cleanup_cmd=""
    local areas_error_file="" areas_file=""

    cleanup() {
      set +e

      # Detach target first (flush writes)
      if [[ -n "${dst_dev}" ]]; then
        if [[ "${kind}" == "file-qcow2" || "${kind}" == "file-raw" ]]; then
          v2k_nbd_disconnect "${dst_dev}" >/dev/null 2>&1 || true
        else
          [[ -b "${dst_dev}" ]] && blockdev --flushbufs "${dst_dev}" >/dev/null 2>&1 || true
        fi
      fi

      # Detach source
      # NOTE:
      #   src_dev is connected by nbd-client (unix socket export).
      #   If v2k_nbd_disconnect is implemented with qemu-nbd -d only,
      #   src_dev will leak and remain connected (e.g., /dev/nbd0).
      if [[ -n "${src_dev}" ]]; then
        # try nbd-client detach first (safe even if not connected)
        nbd-client -d "${src_dev}" >/dev/null 2>&1 || true
        # then try qemu-nbd detach as fallback (safe even if not connected)
        qemu-nbd -d "${src_dev}" >/dev/null 2>&1 || true
        # keep legacy helper as well (in case it has extra logic)
        v2k_nbd_disconnect "${src_dev}" >/dev/null 2>&1 || true
      fi

      # Stop nbdkit safely (PID ONLY; verify cmdline contains sock token)
      v2k_nbdkit_stop "${pidfile}" "${sock}" >/dev/null 2>&1 || true

      [[ -n "${sock}" ]] && rm -f "${sock}" >/dev/null 2>&1 || true
      [[ -n "${pidfile}" ]] && rm -f "${pidfile}" >/dev/null 2>&1 || true
      if [[ -n "${areas_error_file}" ]]; then
        rm -f "${areas_error_file}" >/dev/null 2>&1 || true
      fi
      if [[ -n "${areas_file}" ]]; then
        rm -f "${areas_file}" >/dev/null 2>&1 || true
      fi

      [[ -n "${src_dev}" ]] && v2k_nbd_free "${src_dev}" >/dev/null 2>&1 || true
      if [[ -n "${target_cleanup_cmd}" ]]; then
        eval "${target_cleanup_cmd}" >/dev/null 2>&1 || true
      fi
      if [[ -n "${dst_dev}" && ( "${kind}" == "file-qcow2" || "${kind}" == "file-raw" ) ]]; then
        v2k_nbd_free "${dst_dev}" >/dev/null 2>&1 || true
      fi
    }
    # NOTE: keep trap as safety net, but ensure cleanup routines never kill our own shell.
    trap cleanup EXIT INT TERM

    # Allocate NBD devices
    src_dev="$(v2k_nbd_alloc)"
    if [[ "${kind}" == "block-device" ]]; then
      dst_dev="${target_path}"
    elif [[ "${kind}" == "rbd" ]]; then
      dst_dev=""
    else
      dst_dev="$(v2k_nbd_alloc)"
    fi

    # Prepare unique socket/pidfile (avoid collisions across parallel runs)
    sock="$(mktemp -u /tmp/v2k_src.XXXXXX.sock)"
    pidfile="$(mktemp /tmp/v2k_nbdkit.XXXXXX.pid)"
    rm -f "${sock}" >/dev/null 2>&1 || true

    # Explicit cleanup (do not rely on trap). Safe to call multiple times.
    local cleaned=0
    cleanup_patch() {
      [[ "${cleaned}" -eq 1 ]] && return 0
      cleaned=1

      # Detach/destroy in reverse order
      nbd-client -d "${src_dev}" >/dev/null 2>&1 || true
      if [[ "${kind}" == "file-qcow2" || "${kind}" == "file-raw" ]]; then
        v2k_nbd_disconnect "${dst_dev}" >/dev/null 2>&1 || true
      elif [[ -n "${dst_dev}" ]]; then
        [[ -b "${dst_dev}" ]] && blockdev --flushbufs "${dst_dev}" >/dev/null 2>&1 || true
      fi
      v2k_nbd_disconnect "${src_dev}" >/dev/null 2>&1 || true

      v2k_nbdkit_stop "${pidfile}" "${sock}" >/dev/null 2>&1 || true
      rm -f "${sock}" >/dev/null 2>&1 || true

      v2k_nbd_free "${src_dev}" >/dev/null 2>&1 || true
      if [[ -n "${target_cleanup_cmd}" ]]; then
        eval "${target_cleanup_cmd}" >/dev/null 2>&1 || true
      fi
      if [[ "${kind}" == "file-qcow2" || "${kind}" == "file-raw" ]]; then
        v2k_nbd_free "${dst_dev}" >/dev/null 2>&1 || true
      fi
    }

    local logdir="${V2K_WORKDIR}/logs"; mkdir -p "${logdir}"
    nbdlog="${logdir}/nbdkit_${which}_${idx}.log"
    v2k_event INFO "sync.${which}" "${disk_id}" "nbdkit_log" "{\"path\":\"${nbdlog}\"}"

    # Query changed areas via pyvmomi helper
    export VCENTER_HOST="${GOVC_URL:?missing GOVC_URL}"
    export VCENTER_USER="${GOVC_USERNAME:?missing GOVC_USERNAME}"
    export VCENTER_PASS="${GOVC_PASSWORD:?missing GOVC_PASSWORD}"
    export VCENTER_INSECURE="${GOVC_INSECURE:-1}"

    local last_change_id
    last_change_id="$(jq -r ".disks[$idx].cbt.last_change_id // empty" "${manifest}" 2>/dev/null || true)"

    local areas_json areas_error_text areas_query_rc
    local -a selector_args=(
      --vm "$(jq -r '.source.vm.name' "${manifest}")"
      --snapshot "${snap_name}"
      --disk-id "${disk_id}"
      --change-id "${last_change_id}"
    )
    if [[ -n "${device_key}" && "${device_key}" != "null" ]]; then
      selector_args+=(--device-key "${device_key}")
    fi
    areas_error_file="$(mktemp)"
    if areas_json="$(v2k_python "${V2K_PY_DIR}/vmware_changed_areas.py" \
        "${selector_args[@]}" 2>"${areas_error_file}")"; then
      areas_query_rc=0
    else
      areas_query_rc=$?
      areas_error_text="$(tr '\n' ' ' < "${areas_error_file}" | sed -E 's/[[:space:]]+/ /g' | head -c 1500)"
      rm -f "${areas_error_file}"
      v2k_event ERROR "sync.${which}" "${disk_id}" "cbt_query_failed" \
        "$(jq -nc \
          --argjson code "${areas_query_rc}" \
          --arg device_key "${device_key}" \
          --arg error "${areas_error_text}" \
          '{code:$code,device_key:$device_key,error:$error}')"
      echo "VMware CBT query failed for disk=${disk_id}: ${areas_error_text}" >&2
      exit 44
    fi
    if [[ -s "${areas_error_file}" ]]; then
      cat "${areas_error_file}" >&2
    fi
    rm -f "${areas_error_file}"

    # IMPORTANT: snapshot view must read from snapshot disk backing (delta chain top).
    local snap_vmdk_path
    snap_vmdk_path="$(printf '%s' "${areas_json}" | jq -r '.vmdk_path // empty')"
    if [[ -z "${snap_vmdk_path}" ]]; then
      echo "Failed to resolve snapshot vmdk_path for disk=${disk_id} snapshot=${snap_name}. Cannot patch without snapshot disk chain." >&2
      exit 41
    fi

    local areas_count bytes_total new_change_id coverage_json coverage_record coverage_event
    areas_count="$(echo "${areas_json}" | jq -r '.areas|length')"
    bytes_total="$(echo "${areas_json}" | jq -r '[.areas[].length] | add // 0')"
    new_change_id="$(echo "${areas_json}" | jq -r '.new_change_id // empty')"
    coverage_json="$(echo "${areas_json}" | jq -c '.coverage // null')"

    if ! v2k_validate_cbt_coverage "${areas_json}" "${size_bytes}"; then
      coverage_event="$(jq -nc \
        --arg disk_id "${disk_id}" \
        --argjson expected_size "${size_bytes}" \
        --argjson coverage "${coverage_json}" \
        '{disk_id:$disk_id,expected_size:$expected_size,coverage:$coverage}')"
      v2k_event ERROR "sync.${which}" "${disk_id}" "cbt_coverage_incomplete" "${coverage_event}"
      echo "Incomplete VMware CBT coverage for disk=${disk_id}; refusing to apply changes or advance changeId." >&2
      exit 44
    fi

    coverage_record="$(jq -c \
      --arg phase "${which}" \
      --arg start_change_id "${last_change_id}" \
      --arg new_change_id "${new_change_id}" \
      --arg ts "$(date +"%Y-%m-%dT%H:%M:%S%z" | sed 's/\([+-][0-9][0-9]\)\([0-9][0-9]\)$/\1:\2/')" \
      --argjson areas "${areas_count}" \
      --argjson bytes "${bytes_total}" \
      '.coverage + {
        phase:$phase,
        start_change_id:$start_change_id,
        new_change_id:$new_change_id,
        areas:$areas,
        bytes:$bytes,
        ts:$ts
      }' <<<"${areas_json}")"

    echo "DEBUG: CBT coverage for disk ${disk_id}: ${coverage_record}" >&2

    # No changed areas is a valid no-op incremental/final sync.
    if [[ "${areas_count}" -eq 0 ]]; then
      v2k_event INFO "sync.${which}" "${disk_id}" "no_changes" \
        "$(jq -nc --argjson coverage "${coverage_json}" '{coverage:$coverage}')"
      v2k_manifest_record_patch_success \
        "${manifest}" "${idx}" "${which}" \
        "${last_change_id}" "${new_change_id}" "${coverage_record}" 0 0
      v2k_event INFO "sync.${which}" "${disk_id}" "disk_done" \
        "$(jq -nc --argjson coverage "${coverage_json}" \
          '{bytes_written:0,areas:0,coverage:$coverage}')"
      cleanup_patch
      return 0
    fi

    v2k_event INFO "sync.${which}" "${disk_id}" "changed_areas_fetched" \
      "$(jq -nc \
        --argjson areas "${areas_count}" \
        --argjson bytes "${bytes_total}" \
        --argjson coverage "${coverage_json}" \
        '{areas:$areas,bytes:$bytes,coverage:$coverage}')"

    # Start nbdkit (read-only) for snapshot view (do NOT swallow failures)
    # IMPORTANT: run in background and wait for pidfile/socket readiness.
    local nbdkit_bin nbdkit_plugin vddk_ld_library_path vddk_config
    nbdkit_bin="$(v2k_compat_nbdkit_bin)"
    nbdkit_plugin="$(v2k_compat_nbdkit_vddk_plugin)"
    vddk_ld_library_path="$(v2k_compat_vddk_ld_library_path)"
    vddk_config="$(v2k_compat_vddk_config_file)"

    echo "[INFO] nbdkit binary: ${nbdkit_bin}" >> "${nbdlog}"
    echo "[INFO] VDDK libdir: ${VDDK_LIBDIR}" >> "${nbdlog}"
    echo "[INFO] VDDK config: ${vddk_config}" >> "${nbdlog}"
    local password_fd
    exec {password_fd}< <(printf '%s' "${VDDK_PASSWORD}")
    passfile="/proc/self/fd/${password_fd}"
    LD_LIBRARY_PATH="${vddk_ld_library_path}" \
    "${nbdkit_bin}" -r -U "${sock}" -P "${pidfile}" "${nbdkit_plugin}" \
      libdir="${VDDK_LIBDIR}" \
      config="${vddk_config}" \
      server="${server}" \
      user="${VDDK_USER}" \
      password=+"${passfile}" \
      thumbprint="${thumbprint}" \
      vm="moref=${vm_moref}" \
      snapshot="${snap_moref}" \
      transports=nbd:nbdssl \
      file="${snap_vmdk_path}" >>"$nbdlog" 2>&1 &
    nbdkit_bg_pid=$!

    # Wait for pidfile creation (race-safe) and ensure process is alive
    for _ in {1..50}; do
      [[ -s "${pidfile}" ]] && break
      kill -0 "${nbdkit_bg_pid}" >/dev/null 2>&1 || break
      sleep 0.1
    done
    if [[ ! -s "${pidfile}" ]]; then
      echo "nbdkit did not create pidfile: ${pidfile}" >&2
      tail -n 80 "${nbdlog}" >&2 || true
      cleanup_patch
      exit 42
    fi
    local nbdkit_pid
    nbdkit_pid="$(cat "${pidfile}" 2>/dev/null || true)"
    if [[ -z "${nbdkit_pid}" || ! -d "/proc/${nbdkit_pid}" ]]; then
      echo "nbdkit process not running (pid=${nbdkit_pid})" >&2
      tail -n 80 "${nbdlog}" >&2 || true
      cleanup_patch
      exit 43
    fi

    if ! v2k_wait_unix_socket "${sock}" 30 1; then
      cleanup_patch
      v2k_event ERROR "sync.${which}" "${disk_id}" "nbdkit_socket_not_ready" "{\"sock\":\"${sock}\"}"
      exit 40
    fi

    # Connect source socket to src_dev
    nbd-client -u -N default "${sock}" "${src_dev}" >/dev/null

    # Map target to dst_dev
    if [[ "${kind}" != "block-device" ]]; then
      local -a target_prepare_args=(--kind "${kind}" --path "${target_path}" --size-bytes "${size_bytes}")
      if [[ -n "${dst_dev}" ]]; then
        target_prepare_args+=(--nbd-dev "${dst_dev}")
      fi
      prepare_target_device "${target_prepare_args[@]}" >/dev/null
      dst_dev="${V2K_TARGET_BLOCKDEV:-${dst_dev}}"
      target_cleanup_cmd="${V2K_TARGET_CLEANUP_CMD:-}"
      udevadm settle >/dev/null 2>&1 || true
      sleep 1
    fi

    local sparse_zero="off"
    if [[ "${kind}" == "rbd" ]] && v2k_rbd_sparse_enabled; then
      sparse_zero="on"
      v2k_event INFO "sync.${which}" "${disk_id}" "rbd_sparse_patch_enabled" \
        "{\"target\":\"${target_path}\",\"method\":\"blkdiscard\",\"chunk\":${chunk}}"
    fi

    if [[ "${areas_count}" -gt 0 ]]; then
      # Do not pass the complete CBT payload as a command-line argument.
      # Linux limits a single execve(2) argument (commonly 128 KiB), so a VM
      # with thousands of changed extents can fail before Python even starts.
      # A mode-0600 file keeps argv bounded and is cleaned by the subshell trap.
      areas_file="$(mktemp "${V2K_WORKDIR}/.cbt_areas_${which}_${idx}.XXXXXX.json")"
      chmod 600 "${areas_file}"
      builtin printf '%s\n' "${areas_json}" > "${areas_file}"

      local patch_apply_rc=0
      v2k_event INFO "sync.${which}" "${disk_id}" "patch_apply_start" \
        "$(jq -nc --argjson areas "${areas_count}" --argjson bytes "${bytes_total}" \
          '{areas:$areas,bytes:$bytes,input:"file"}')"
      if v2k_python "${V2K_PY_DIR}/patch_apply.py" \
        --source "${src_dev}" \
        --target "${dst_dev}" \
        --areas-file "${areas_file}" \
        --coalesce-gap "${coalesce_gap}" \
        --chunk "${chunk}" \
        --target-kind "${kind}" \
        --sparse-zero "${sparse_zero}"; then
        :
      else
        patch_apply_rc=$?
        v2k_event ERROR "sync.${which}" "${disk_id}" "patch_apply_failed" \
          "$(jq -nc --argjson code "${patch_apply_rc}" --argjson areas "${areas_count}" \
            --argjson bytes "${bytes_total}" '{code:$code,areas:$areas,bytes:$bytes,input:"file"}')"
        cleanup_patch
        exit 41
      fi
      rm -f "${areas_file}"
      areas_file=""
      v2k_event INFO "sync.${which}" "${disk_id}" "patch_apply_done" \
        "$(jq -nc --argjson areas "${areas_count}" --argjson bytes "${bytes_total}" \
          '{areas:$areas,bytes:$bytes,input:"file"}')"
    fi

    sync || true
    if [[ "${kind}" != "block-device" ]]; then
      [[ -b "${dst_dev}" ]] && blockdev --flushbufs "${dst_dev}" >/dev/null 2>&1 || true
    fi

    # Publish CBT state, counters, sequence and completion timestamp together,
    # only after the target writes have completed and buffers were flushed.
    v2k_manifest_record_patch_success \
      "${manifest}" "${idx}" "${which}" \
      "${last_change_id}" "${new_change_id}" "${coverage_record}" \
      "${bytes_total}" "${areas_count}"

    v2k_event INFO "sync.${which}" "${disk_id}" "disk_done" \
      "$(jq -nc \
        --argjson bytes_written "${bytes_total}" \
        --argjson areas "${areas_count}" \
        --argjson coverage "${coverage_json}" \
        '{bytes_written:$bytes_written,areas:$areas,coverage:$coverage}')"

    cleanup_patch
  )
}
