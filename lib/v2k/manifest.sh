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
# Requires: jq
# ---------------------------------------------------------------------

set -euo pipefail

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/preallocation.sh"
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/disk_cache.sh"

V2K_ROOT_DIR="${V2K_ROOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
V2K_LIB_DIR="${V2K_LIB_DIR:-${V2K_ROOT_DIR}/lib/v2k}"
if [[ ! -f "${V2K_LIB_DIR}/compat.sh" ]]; then
  V2K_ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
  V2K_LIB_DIR="${V2K_ROOT_DIR}/lib/ablestack-qemu-exec-tools/v2k"
fi
# shellcheck source=/dev/null
source "${V2K_LIB_DIR}/compat.sh"

# Manifest helpers
# - manifest.json is the source of truth for pipeline steps
# - Use jq to mutate (atomic write)

v2k_manifest_path() {
  echo "${V2K_MANIFEST:?Manifest path not set}"
}

v2k_manifest_now() {
  date +"%Y-%m-%dT%H:%M:%S%z" \
    | sed 's/\([+-][0-9][0-9]\)\([0-9][0-9]\)$/\1:\2/'
}

# ---------------------------------------------------------------------
# Runtime helpers (split-run/state machine)
# [추가: 런타임(split/state machine) 헬퍼]
# ---------------------------------------------------------------------

v2k_manifest_runtime_set() {
  # Usage: v2k_manifest_runtime_set <manifest> <jq_path> <json_value>
  local manifest="$1" path="$2" value_json="${3:-null}"

  # Legacy orchestrator paths used to write only runtime.split, leaving the
  # authoritative phases marker and timestamps inconsistent. Route those
  # exact completion writes through the atomic dual-view helper.
  if [[ "${value_json}" == "true" ]]; then
    case "${path}" in
      .runtime.split.phase1.done)
        v2k_manifest_mark_split_done "${manifest}" "phase1"
        return
        ;;
      .runtime.split.phase2.done)
        v2k_manifest_mark_split_done "${manifest}" "phase2"
        return
        ;;
    esac
  fi

  local tmp
  tmp="$(mktemp)"
  jq --arg path "${path}" --argjson v "${value_json}" '
    .runtime = (.runtime // {}) |
    (setpath(($path|ltrimstr(".")|split(".")); $v))
  ' "${manifest}" > "${tmp}" && mv "${tmp}" "${manifest}"
}

v2k_manifest_set_rbd_mapped_device() {
  # Usage: v2k_manifest_set_rbd_mapped_device <manifest> <disk_id> <uri> <dev_path>
  local manifest="$1" disk_id="$2" uri="$3" dev_path="$4"
  local ts tmp
  ts="$(date +"%Y-%m-%dT%H:%M:%S%z" | sed 's/\([+-][0-9][0-9]\)\([0-9][0-9]\)$/\1:\2/')"
  tmp="$(mktemp)"
  jq --arg disk_id "${disk_id}" --arg uri "${uri}" --arg dev_path "${dev_path}" --arg ts "${ts}" '
    .runtime = (.runtime // {})
    | .runtime.rbd = (.runtime.rbd // {})
    | .runtime.rbd.mapped = (.runtime.rbd.mapped // {})
    | .runtime.rbd.mapped[$disk_id] = {
        uri: $uri,
        dev_path: $dev_path,
        mapped: true,
        ts: $ts
      }
  ' "${manifest}" > "${tmp}" && mv "${tmp}" "${manifest}"
}

v2k_manifest_get_rbd_mapped_device() {
  # Usage: v2k_manifest_get_rbd_mapped_device <manifest> <disk_id>
  local manifest="$1" disk_id="$2"
  jq -c --arg disk_id "${disk_id}" '.runtime.rbd.mapped[$disk_id] // null' "${manifest}" 2>/dev/null
}

v2k_manifest_clear_rbd_mapped_device() {
  # Usage: v2k_manifest_clear_rbd_mapped_device <manifest> <disk_id>
  local manifest="$1" disk_id="$2"
  local tmp
  tmp="$(mktemp)"
  jq --arg disk_id "${disk_id}" '
    .runtime = (.runtime // {})
    | .runtime.rbd = (.runtime.rbd // {})
    | .runtime.rbd.mapped = ((.runtime.rbd.mapped // {}) | del(.[$disk_id]))
  ' "${manifest}" > "${tmp}" && mv "${tmp}" "${manifest}"
}
v2k_manifest_init() {
  local manifest="$1" run_id="$2" workdir="$3" vm="$4" vcenter="$5" mode="$6" dst="$7" inv_json="$8"
  local target_provider="${9:-libvirt}" cloud_json="${10:-}"
  [[ -n "${cloud_json}" ]] || cloud_json="{}"

  local created_at
  created_at="$(date +"%Y-%m-%dT%H:%M:%S%z" | sed 's/\([+-][0-9][0-9]\)\([0-9][0-9]\)$/\1:\2/')"

  # VDDK(vCenter 중심) 메타데이터 오버레이
  # - V2K_VDDK_SERVER: vCenter host/ip (권장)
  # - V2K_VDDK_THUMBPRINT: vCenter SSL SHA1 thumbprint (권장)
  # - V2K_VDDK_USER: 선택(cred_file 내부의 VDDK_USER/VDDK_PASSWORD와 함께 사용)
  # - V2K_VDDK_CRED_FILE: workdir 하위에 복사된 vddk.cred 경로
  local vcenter_host vddk_server vddk_thumbprint vddk_user vddk_cred_file
  vcenter_host="$(printf '%s' "${vcenter}" | sed -E 's#^[a-zA-Z]+://##; s#/.*$##; s#^.*@##; s#:[0-9]+$##')"
  vddk_server="${V2K_VDDK_SERVER-}"
  vddk_thumbprint="${V2K_VDDK_THUMBPRINT-}"
  vddk_user="${V2K_VDDK_USER-}"
  vddk_cred_file="${V2K_VDDK_CRED_FILE-}"

  local compat_requested_profile compat_selected_profile compat_detected_vcenter_version compat_detected_esxi_version
  local compat_root compat_govc_bin compat_python_bin compat_vddk_libdir compat_nbdkit_bin compat_nbdkit_plugin
  compat_requested_profile="${V2K_COMPAT_PROFILE:-auto}"
  compat_selected_profile="${V2K_COMPAT_SELECTED_PROFILE-}"
  compat_detected_vcenter_version="${V2K_COMPAT_DETECTED_VCENTER_VERSION-}"
  compat_detected_esxi_version="${V2K_COMPAT_DETECTED_ESXI_VERSION-}"
  compat_root="${V2K_COMPAT_ROOT-}"
  compat_govc_bin="${V2K_GOVC_BIN-}"
  compat_python_bin="${V2K_PYTHON_BIN-}"
  compat_vddk_libdir="${VDDK_LIBDIR-}"
  compat_nbdkit_bin="${V2K_NBDKIT_BIN-}"
  compat_nbdkit_plugin="${V2K_NBDKIT_VDDK_PLUGIN-}"

  # Optional env overrides (set by engine.sh from CLI options)
  # - V2K_TARGET_FORMAT: qcow2|raw
  # - V2K_TARGET_STORAGE_TYPE: file|block|rbd
  # - V2K_TARGET_STORAGE_MAP_JSON: {"scsi0:0":"/dev/sdb","scsi0:1":"/dev/sdc"} or file override path
  local target_format storage_type storage_map_json
  target_format="${V2K_TARGET_FORMAT:-qcow2}"
  storage_type="${V2K_TARGET_STORAGE_TYPE:-file}"
  storage_map_json="${V2K_TARGET_STORAGE_MAP_JSON-}"
  if [[ -z "${storage_map_json}" ]]; then
    storage_map_json="{}"
  fi

  # Optional env override (set by engine.sh init option --force-block-device)
  local force_block_device
  force_block_device="${V2K_FORCE_BLOCK_DEVICE:-0}"

  # NOTE: vddk_* locals are already declared above. (remove duplicate locals)

  case "${target_format}" in
    qcow2|raw) ;;
    *) echo "Unsupported target format: ${target_format}" >&2; return 2;;
  esac

  case "${storage_type}" in
    file|block|rbd) ;;
    *) echo "Unsupported storage type: ${storage_type}" >&2; return 2;;
  esac

  image_preallocation_resolve "${storage_type}" "${target_format}" "${V2K_TARGET_PREALLOCATION-}" "${V2K_TARGET_PREALLOCATION_SET:-0}" "" "${V2K_PREALLOCATION_SOURCE:-cli}" || return $?

  # inventory JSON은 단일 JSON 객체여야 하며 정규 형식이어야 함(깨지면 즉시 실패)
  local inv_compact
  if ! inv_compact="$(printf '%s' "${inv_json}" | jq -c '.' 2>/dev/null)"; then
    echo "[ERR] inv_json is not a single valid JSON object." >&2
    echo "------ inv_json raw (first 400 chars) ------" >&2
    printf '%s' "${inv_json}" | head -c 400 >&2
    echo >&2
    return 2
  fi

  # storage_map / cloud JSON 정규화
  local map_compact cloud_compact
  if ! map_compact="$(printf '%s' "${storage_map_json}" | jq -c '.' 2>/dev/null)"; then
    echo "[ERR] V2K_TARGET_STORAGE_MAP_JSON is not valid JSON: ${storage_map_json}" >&2
    return 2
  fi
  case "${target_provider}" in
    libvirt|ablestack-cloud) ;;
    *) echo "Unsupported target provider: ${target_provider}" >&2; return 2;;
  esac
  if [[ -z "${cloud_json}" ]]; then
    cloud_json="{}"
  fi
  if ! cloud_compact="$(printf '%s' "${cloud_json}" | jq -c '.' 2>/dev/null)"; then
    echo "[ERR] cloud target JSON is not valid JSON: ${cloud_json}" >&2
    return 2
  fi

  local vmhash
  vmhash="$(jq -r '.vm.name // ""' <<<"${inv_compact}" | sha256sum | awk '{print substr($1,1,8)}')"
  [[ -n "${vmhash}" ]] || vmhash="00000000"

  # 검증된 inv_json을 stdin으로 jq에 전달
  printf '%s' "${inv_compact}" | jq -c \
    --arg schema "ablestack-v2k/manifest-v1" \
    --arg run_id "${run_id}" \
    --arg created_at "${created_at}" \
    --arg workdir "${workdir}" \
    --arg vcenter "${vcenter}" \
    --arg mode "${mode}" \
    --arg dst "${dst}" \
    --arg fmt "${target_format}" \
    --arg st "${storage_type}" \
    --arg preallocation "${IMAGE_PREALLOCATION_MODE}" \
    --arg preallocation_source "${IMAGE_PREALLOCATION_SOURCE}" \
    --arg target_provider "${target_provider}" \
    --arg force_block_device "${force_block_device}" \
    --arg vcenter_host "${vcenter_host}" \
    --arg vddk_server "${vddk_server}" \
    --arg vddk_thumbprint "${vddk_thumbprint}" \
    --arg vddk_user "${vddk_user}" \
    --arg vddk_cred_file "${vddk_cred_file}" \
    --arg compat_requested_profile "${compat_requested_profile}" \
    --arg compat_selected_profile "${compat_selected_profile}" \
    --arg compat_detected_vcenter_version "${compat_detected_vcenter_version}" \
    --arg compat_detected_esxi_version "${compat_detected_esxi_version}" \
    --arg compat_root "${compat_root}" \
    --arg compat_govc_bin "${compat_govc_bin}" \
    --arg compat_python_bin "${compat_python_bin}" \
    --arg compat_vddk_libdir "${compat_vddk_libdir}" \
    --arg compat_nbdkit_bin "${compat_nbdkit_bin}" \
    --arg compat_nbdkit_plugin "${compat_nbdkit_plugin}" \
    --arg vmhash "${vmhash}" \
    --argjson storage_map "${map_compact}" \
    --argjson cloud "${cloud_compact}" \
    '
    def strip_vim_url($u):
      ($u|tostring)
      | sub("^https?://";"")
      | sub("/sdk$";"")
      | sub("/$";"");

    . as $inv

    # inventory 검증
    | if ($inv.disks|type) != "array" then error("inventory_json .disks is not array") else . end
    | if ($inv.disks|length) == 0 then error("inventory_json .disks is empty") else . end

    # 확장자는 파일 타입에서만 사용
    | ($fmt) as $ext

    # VM 이름 정규화 + 해시
    | ($inv.vm.name|tostring) as $vmname_raw
    | ($vmname_raw
        | gsub("[/\\\\]"; "_")
        | gsub("[[:cntrl:]]"; "_")
        | gsub("[[:space:]]+"; "_")
        | gsub("^[.]+$"; "_")
        | gsub("^[.]"; "_")
        | gsub("_+"; "_")
      ) as $vmname_norm
    | (if ($vmname_norm|length) > 0 then $vmname_norm else "vm" end) as $vmname
    | ($vmname + "-" + $vmhash) as $vmname_file

    # 디스크 배열 변환: to_entries의 key를 인덱스로 사용
    | ($inv.disks
        | to_entries
        | map(
            . as $e
            | ($e.key|tostring) as $idx
            | ($e.value.disk_id) as $disk_id
            | ($storage_map[$disk_id] // "") as $override
            | ($override|tostring) as $ov

            | ($e.value + {
                cbt:{ enabled:false, base_change_id:"", last_change_id:"" },
                snapshots:{ base:{name:"",ref:""}, incr:{name:"",ref:""}, final:{name:"",ref:""}, use_current_for_final:false },
                transfer:{
                  target_path: (
                    if ($ov|length) > 0 then
                      $ov
                    else
                      if $st=="file" then
                        ($dst + "/" + $vmname_file + "-disk" + $idx + "." + $ext)
                      else
                        ""
                      end
                    end
                  ),
                  base_done:false,
                  incr_seq:0,
                  last_synced_at:"",
                  last_sync:null
                },
                metrics:{ base_bytes_written:0, incr_bytes_written:0, incr_areas:0 }
              })
          )
      ) as $disks

    # block/rbd 타입이면 map은 필수
    | if ($st=="block" or $st=="rbd") then
        if ([ $disks[] | select(.transfer.target_path=="" or .transfer.target_path=="null") ] | length) > 0 then
          error("target.storage.type=" + $st + " requires target.storage.map for all disks")
        else . end
      else . end

    # rbd 타입이면 각 target_path가 rbd:로 시작해야 함
    | if $st=="rbd" then
        if ([ $disks[] | select((.transfer.target_path|tostring|startswith("rbd:"))|not) ] | length) > 0 then
          error("target.storage.type=rbd requires transfer.target_path to start with rbd:")
        else . end
      else . end

    # target_path 중복 방지
    | ( [ $disks[] | .transfer.target_path ] as $paths
        | if (($paths|length) != (($paths|sort|unique)|length)) then
            error("Duplicate transfer.target_path detected")
          else . end
      )

    | {
        schema: $schema,
        run: { run_id: $run_id, created_at: $created_at, workdir: $workdir },
        source: {
          type:"vmware",
          mode:$mode,
          vcenter:$vcenter,
          vm:$inv.vm,
          controller_plan:($inv.controller_plan // {}),

          # ESXi host where the VM is currently running (kept for future use)
          esxi_host: ($inv.esxi_host // ""),
          esxi_name: ($inv.esxi_name // ""),
          esxi_version: ($inv.esxi_version // ""),
          esxi_thumbprint: ($inv.esxi_thumbprint // ""),

          # VDDK 접근 정보 (vCenter 중심)
          # - server: 기본 vCenter host (override 가능)
          # - thumbprint: vCenter SSL SHA1 thumbprint (override 가능)
          # - cred_file: VDDK_USER/VDDK_PASSWORD[/VDDK_SERVER/VDDK_THUMBPRINT] 포함
          vddk: {
            server: (if ($vddk_server|length) > 0 then $vddk_server else $vcenter_host end),
            thumbprint: (if ($vddk_thumbprint|length) > 0 then $vddk_thumbprint else "" end),
            user: (if ($vddk_user|length) > 0 then $vddk_user else "" end),
            cred_file: (if ($vddk_cred_file|length) > 0 then $vddk_cred_file else "" end)
          },
          compat: {
            requested_profile: (if ($compat_requested_profile|length) > 0 then $compat_requested_profile else "auto" end),
            selected_profile: (if ($compat_selected_profile|length) > 0 then $compat_selected_profile else "" end),
            detected_vcenter_version: (if ($compat_detected_vcenter_version|length) > 0 then $compat_detected_vcenter_version else "" end),
            detected_esxi_version: (if ($compat_detected_esxi_version|length) > 0 then $compat_detected_esxi_version else "" end),
            compat_root: (if ($compat_root|length) > 0 then $compat_root else "" end),
            tools: {
              govc_bin: (if ($compat_govc_bin|length) > 0 then $compat_govc_bin else "" end),
              python_bin: (if ($compat_python_bin|length) > 0 then $compat_python_bin else "" end),
              vddk_libdir: (if ($compat_vddk_libdir|length) > 0 then $compat_vddk_libdir else "" end),
              nbdkit_bin: (if ($compat_nbdkit_bin|length) > 0 then $compat_nbdkit_bin else "" end),
              nbdkit_vddk_plugin: (if ($compat_nbdkit_plugin|length) > 0 then $compat_nbdkit_plugin else "" end)
            }
          }
        },
        target: {
          type:"kvm",
          provider:$target_provider,
          format:$fmt,
          dst_root:$dst,
          storage:{
            type:$st,
            preallocation:(if $preallocation == "" then null else $preallocation end),
            preallocation_source:$preallocation_source,
            map:$storage_map,
            force_block_device: ($force_block_device == "1")
          },
          libvirt:{ name:$inv.vm.name, uefi:true, tpm:false },
          cloud:$cloud
        },
        disks: $disks,
        policy:{purge_snapshots_on_success:true},
        phases:{
          init:{done:false, ts:""},
          cbt_enable:{done:false, ts:""},
          base_sync:{done:false, ts:""},
          incr_sync:{done:false, ts:""},
          final_sync:{done:false, ts:""},
          cutover:{done:false, ts:""}
        },
        runtime:{
          split:{phase1:{done:false,ts:""},phase2:{done:false,ts:""}},
          source_validation:{
            status:"pending",
            policy_version:1,
            supported_controllers:["ide","scsi","sata"],
            unsupported_disks:[]
          },
          cloud:{},
          progress:{percent:0,last_step:""},
          sync_within_deadline:null,
          sync_issues:[],
          last_error:{code:0,reason:"",ts:""}
        }
      }
  ' > "${manifest}"
  migration_disk_cache_configure v2k "$manifest" 1 || return $?

}

v2k_manifest_validate_source_disk_controllers() {
  local manifest="$1"
  local ts tmp status

  [[ -f "${manifest}" ]] || return 2
  ts="$(v2k_manifest_now)"
  tmp="$(mktemp "${manifest}.tmp.XXXXXX")"
  chmod 600 "${tmp}" 2>/dev/null || true

  if ! jq \
      --arg ts "${ts}" '
      def normalized_kind($disk):
        (($disk.controller.kind // "") | tostring | ascii_downcase) as $kind
        | (($disk.controller.type // "") | tostring | ascii_downcase) as $type
        | (($disk.disk_id // "") | tostring | ascii_downcase) as $disk_id
        | if (["ide","scsi","sata","nvme"] | index($kind)) != null then $kind
          elif ($type | test("nvme")) then "nvme"
          elif ($type | test("idecontroller")) then "ide"
          elif ($type | test("sata|ahci")) then "sata"
          elif ($type | test("scsi|lsilogic|paravirtual|pvscsi|buslogic")) then "scsi"
          elif ($disk_id | test("^nvme[0-9]+:[0-9]+$")) then "nvme"
          elif ($disk_id | test("^ide[0-9]+:[0-9]+$")) then "ide"
          elif ($disk_id | test("^scsi[0-9]+:[0-9]+$")) then "scsi"
          elif ($disk_id | test("^sata[0-9]+:[0-9]+$")) then "sata"
          else "unknown"
          end;

      def supported_address($kind; $disk_id):
        ((["ide","scsi","sata"] | index($kind)) != null)
        and (($disk_id | tostring | ascii_downcase)
          | test("^" + $kind + "[0-9]+:[0-9]+$"));

      .disks = (
        (.disks // [])
        | to_entries
        | map(
            .key as $idx
            | .value
            | normalized_kind(.) as $kind
            | ((.disk_id // "") | tostring) as $disk_id
            | .role = (if $idx == 0 then "root" else "data" end)
            | .controller = (.controller // {})
            | .controller.kind = $kind
            | .controller.supported = supported_address($kind; $disk_id)
          )
      )
      | ([
          .disks[]
          | select(.controller.supported != true)
          | (.controller.kind // "unknown") as $controller_kind
          | {
              disk_id:(.disk_id // ""),
              device_key:(.device_key // ""),
              role:(.role // ""),
              controller_kind:(.controller.kind // "unknown"),
              controller_type:(.controller.type // "unknown"),
              reason:(
                if $controller_kind == "nvme" then "nvme_support_deferred"
                elif ((["ide","scsi","sata"] | index($controller_kind)) != null)
                  then "controller_address_invalid"
                else "controller_unrecognized"
                end
              )
            }
        ]) as $unsupported
      | .runtime = (.runtime // {})
      | .runtime.source_validation = {
          status:(if ($unsupported | length) == 0 then "passed" else "failed" end),
          policy_version:1,
          validated_at:$ts,
          supported_controllers:["ide","scsi","sata"],
          unsupported_disks:$unsupported
        }
      | if ($unsupported | length) > 0 then
          .runtime.last_error = {
            code:44,
            reason:"unsupported_source_disk_controller",
            ts:$ts,
            details:{unsupported_disks:$unsupported}
          }
        else
          .
        end
    ' "${manifest}" > "${tmp}"; then
    rm -f "${tmp}" >/dev/null 2>&1 || true
    return 2
  fi
  mv -f "${tmp}" "${manifest}"

  status="$(jq -r '.runtime.source_validation.status // "failed"' "${manifest}" 2>/dev/null || echo failed)"
  [[ "${status}" == "passed" ]] && return 0
  return 44
}

v2k_manifest_source_controller_validation_is_done() {
  local manifest="$1"
  jq -e '
    .runtime.source_validation.status == "passed"
    and (.runtime.source_validation.policy_version // 0) >= 1
    and (.runtime.source_validation.supported_controllers == ["ide","scsi","sata"])
    and ([.disks[]? | select(.controller.supported != true)] | length) == 0
  ' "${manifest}" >/dev/null 2>&1
}

v2k_manifest_get_compat_requested_profile() {
  local manifest="$1"
  jq -r '.source.compat.requested_profile // "auto"' "${manifest}" 2>/dev/null
}

v2k_manifest_get_compat_selected_profile() {
  local manifest="$1"
  jq -r '.source.compat.selected_profile // empty' "${manifest}" 2>/dev/null
}

v2k_manifest_get_compat_detected_vcenter_version() {
  local manifest="$1"
  jq -r '.source.compat.detected_vcenter_version // empty' "${manifest}" 2>/dev/null
}

v2k_manifest_get_compat_detected_esxi_version() {
  local manifest="$1"
  jq -r '.source.compat.detected_esxi_version // empty' "${manifest}" 2>/dev/null
}

v2k_manifest_get_compat_root() {
  local manifest="$1"
  jq -r '.source.compat.compat_root // empty' "${manifest}" 2>/dev/null
}

v2k_manifest_get_compat_govc_bin() {
  local manifest="$1"
  jq -r '.source.compat.tools.govc_bin // empty' "${manifest}" 2>/dev/null
}

v2k_manifest_get_compat_python_bin() {
  local manifest="$1"
  jq -r '.source.compat.tools.python_bin // empty' "${manifest}" 2>/dev/null
}

v2k_manifest_get_compat_vddk_libdir() {
  local manifest="$1"
  jq -r '.source.compat.tools.vddk_libdir // empty' "${manifest}" 2>/dev/null
}

v2k_manifest_get_compat_nbdkit_bin() {
  local manifest="$1"
  jq -r '.source.compat.tools.nbdkit_bin // empty' "${manifest}" 2>/dev/null
}

v2k_manifest_get_compat_nbdkit_vddk_plugin() {
  local manifest="$1"
  jq -r '.source.compat.tools.nbdkit_vddk_plugin // empty' "${manifest}" 2>/dev/null
}

v2k_manifest_set_compat_requested_profile() {
  local manifest="$1" requested_profile="${2:-auto}"
  local tmp
  tmp="$(mktemp)"
  jq --arg requested_profile "${requested_profile}" '
    .source = (.source // {}) |
    .source.compat = (.source.compat // {}) |
    .source.compat.requested_profile = $requested_profile
  ' "${manifest}" > "${tmp}" && mv "${tmp}" "${manifest}"
}

v2k_manifest_set_compat_selected_profile() {
  local manifest="$1" selected_profile="${2:-}"
  local tmp
  tmp="$(mktemp)"
  jq --arg selected_profile "${selected_profile}" '
    .source = (.source // {}) |
    .source.compat = (.source.compat // {}) |
    .source.compat.selected_profile = $selected_profile
  ' "${manifest}" > "${tmp}" && mv "${tmp}" "${manifest}"
}

v2k_manifest_set_compat_detected_vcenter_version() {
  local manifest="$1" detected_version="${2:-}"
  local tmp
  tmp="$(mktemp)"
  jq --arg detected_version "${detected_version}" '
    .source = (.source // {}) |
    .source.compat = (.source.compat // {}) |
    .source.compat.detected_vcenter_version = $detected_version
  ' "${manifest}" > "${tmp}" && mv "${tmp}" "${manifest}"
}

v2k_manifest_set_compat_detected_esxi_version() {
  local manifest="$1" detected_version="${2:-}"
  local tmp
  tmp="$(mktemp)"
  jq --arg detected_version "${detected_version}" '
    .source = (.source // {}) |
    .source.compat = (.source.compat // {}) |
    .source.compat.detected_esxi_version = $detected_version
  ' "${manifest}" > "${tmp}" && mv "${tmp}" "${manifest}"
}

v2k_manifest_set_compat_tool_paths() {
  local manifest="$1" compat_root="${2:-}" govc_bin="${3:-}" python_bin="${4:-}" vddk_libdir="${5:-}" nbdkit_bin="${6:-}" nbdkit_plugin="${7:-}"
  local tmp
  tmp="$(mktemp)"
  jq \
    --arg compat_root "${compat_root}" \
    --arg govc_bin "${govc_bin}" \
    --arg python_bin "${python_bin}" \
    --arg vddk_libdir "${vddk_libdir}" \
    --arg nbdkit_bin "${nbdkit_bin}" \
    --arg nbdkit_plugin "${nbdkit_plugin}" '
    .source = (.source // {}) |
    .source.compat = (.source.compat // {}) |
    .source.compat.compat_root = $compat_root |
    .source.compat.tools = (.source.compat.tools // {}) |
    .source.compat.tools.govc_bin = $govc_bin |
    .source.compat.tools.python_bin = $python_bin |
    .source.compat.tools.vddk_libdir = $vddk_libdir |
    .source.compat.tools.nbdkit_bin = $nbdkit_bin |
    .source.compat.tools.nbdkit_vddk_plugin = $nbdkit_plugin
  ' "${manifest}" > "${tmp}" && mv "${tmp}" "${manifest}"
}

v2k_manifest_phase_done() {
  local manifest="$1" key="$2"
  local ts
  ts="$(date +"%Y-%m-%dT%H:%M:%S%z" | sed 's/\([+-][0-9][0-9]\)\([0-9][0-9]\)$/\1:\2/')"
  local tmp
  tmp="$(mktemp)"
  jq --arg key "${key}" --arg ts "${ts}" \
    '.phases[$key].done=true | .phases[$key].ts=$ts' "${manifest}" > "${tmp}"
  mv "${tmp}" "${manifest}"
}

# Return 0 if phases[KEY].done==true, else 1
v2k_manifest_phase_is_done() {
  local manifest="$1" key="$2"
  [[ -f "${manifest}" ]] || return 1
  jq -e --arg key "${key}" '.phases[$key].done == true' "${manifest}" >/dev/null 2>&1
}
 
# ---------------------------------------------------------------------
# Policy / state helpers
# ---------------------------------------------------------------------

# Return 0 (true) if migration is considered successfully completed.
# We treat "cutover done" as the success marker.
v2k_manifest_migration_success() {
  local manifest="${1:?manifest.json}"
  v2k_manifest_bool "${manifest}" '.phases.cutover.done == true'
}

# Return 0 (true) if snapshot purge on success is enabled by manifest policy.
# Missing key defaults to true.
v2k_manifest_policy_purge_snapshots_on_success() {
  local manifest="${1:?manifest.json}"
  local v
  v="$(jq -r '.policy.purge_snapshots_on_success // "true"' "${manifest}" 2>/dev/null || echo "true")"
  [[ "${v}" == "true" ]]
}

# Split completion is consumed through two compatibility paths:
# - .phases["split.phaseN"] is the authoritative state-machine marker.
# - .runtime.split.phaseN is used by fleet/status views.
# Persist both in one manifest-local rename so they can never diverge.
v2k_manifest_mark_split_done() {
  local manifest="$1" which="$2"
  local ts tmp

  case "${which}" in
    phase1|phase2) ;;
    *)
      echo "Invalid split completion marker: ${which}" >&2
      return 2
      ;;
  esac

  ts="$(v2k_manifest_now)"
  tmp="$(mktemp "${manifest}.tmp.XXXXXX")"
  chmod 600 "${tmp}" 2>/dev/null || true
  if ! jq --arg which "${which}" --arg ts "${ts}" '
      (.phases["split." + $which] // {}) as $phase_before
      | (.runtime.split[$which] // {}) as $runtime_before
      | (
          if (
            ($phase_before.done // false)
            and (($phase_before.ts // "") | length) > 0
          )
          then $phase_before.ts
          elif (
            ($runtime_before.done // false)
            and (($runtime_before.ts // "") | length) > 0
          )
          then $runtime_before.ts
          else $ts
          end
        ) as $effective_ts
      | .phases = (.phases // {})
      | .phases["split." + $which] = {done:true, ts:$effective_ts}
      | .runtime = (.runtime // {})
      | .runtime.split = (
          .runtime.split
          // {phase1:{done:false,ts:""},phase2:{done:false,ts:""}}
        )
      | .runtime.split[$which] = {done:true, ts:$effective_ts}
      | reduce ["phase1", "phase2"][] as $phase (.;
          (.phases["split." + $phase] // {}) as $phase_view
          | (.runtime.split[$phase] // {}) as $runtime_view
          | .runtime.split[$phase] = {
              done:(
                $phase_view.done
                // $runtime_view.done
                // false
              ),
              ts:(
                if (($phase_view.ts // "") | length) > 0
                then $phase_view.ts
                else ($runtime_view.ts // "")
                end
              )
            }
        )
    ' "${manifest}" > "${tmp}"; then
    rm -f "${tmp}" >/dev/null 2>&1 || true
    return 1
  fi
  mv -f "${tmp}" "${manifest}"
}

v2k_manifest_split_done() {
  local manifest="$1" which="$2"
  jq -r --arg which "${which}" '
    .phases["split." + $which].done
    // .runtime.split[$which].done
    // false
  ' "${manifest}" 2>/dev/null
}

v2k_manifest_split_is_done() {
  local manifest="$1" which="$2"
  [[ -f "${manifest}" ]] || return 1
  if [[ "${which}" == "phase1" ]]; then
    local validation_status
    validation_status="$(jq -r '.runtime.source_validation.status // empty' "${manifest}" 2>/dev/null || true)"
    if [[ -n "${validation_status}" ]]; then
      if ! v2k_manifest_source_controller_validation_is_done "${manifest}"; then
        echo "Phase1 manifest failed IDE/SCSI/SATA disk-controller validation; restart phase1 with a new workdir." >&2
        return 1
      fi
      if [[ "$(jq -r '.target.provider // "libvirt"' "${manifest}" 2>/dev/null || echo libvirt)" == "ablestack-cloud" ]]; then
        if ! declare -F v2k_cloud_target_disk_controller_plan_is_valid >/dev/null 2>&1 \
          || ! v2k_cloud_target_disk_controller_plan_is_valid "${manifest}"; then
          echo "Phase1 manifest has no valid Cloud disk-controller plan; restart phase1 with a new workdir." >&2
          return 1
        fi
      fi
    fi
  fi
  jq -e --arg which "${which}" \
    '.phases["split." + $which].done == true' \
    "${manifest}" >/dev/null 2>&1
}

v2k_manifest_snapshot_set() {
  local manifest="$1" which="$2" name="$3"
  local tmp
  tmp="$(mktemp)"
  jq --arg which "${which}" --arg name "${name}" \
    '.disks |= map(.snapshots[$which].name=$name)' "${manifest}" > "${tmp}"
  mv "${tmp}" "${manifest}"
}

v2k_manifest_record_keep_source_snapshot() {
  local manifest="$1" name="$2" ref="$3" tmp
  tmp="$(mktemp "${manifest}.tmp.XXXXXX")" || return $?
  chmod 600 "$tmp"
  jq --arg name "$name" --arg ref "$ref" '
    .runtime.keep_source_snapshot.ref = $ref
    | .disks |= map(.snapshots.final = {name:$name,ref:$ref})
  ' "$manifest" >"$tmp" && mv -f -- "$tmp" "$manifest"
}

v2k_manifest_get_vm_name() { jq -r '.source.vm.name' "$1"; }
v2k_manifest_get_vcenter() { jq -r '.source.vcenter' "$1"; }


# Return 0 if the manifest indicates a Windows guest, else 1.
#
# We intentionally keep this heuristic broad because inventory fields can vary by govc/vCenter versions.
# Typical signals include guestId/guest_id containing "windows" or guest family/name containing "Windows".
v2k_manifest_is_windows() {
  local manifest="$1"
  [[ -f "${manifest}" ]] || return 1
  jq -re '
    def s($v): ($v // "") | tostring | ascii_downcase;
    (
      [
        s(.source.vm.guestId),
        s(.source.vm.guest_id),
        s(.source.vm.guestFamily),
        s(.source.vm.guest_family),
        s(.source.vm.guestFullName),
        s(.source.vm.guest_full_name),
        s(.source.vm.osFullName),
        s(.source.vm.os_full_name),
        s(.source.vm.config.guestId),
        s(.source.vm.config.guest_id),
        s(.source.vm.guest.guestId),
        s(.source.vm.guest.guest_id),
        s(.source.vm.guest.guestFamily),
        s(.source.vm.guest.guest_full_name),
        s(.source.vm.guest.guestFullName),
        s(.source.vm.guest.fullName),
        s(.source.vm.guest.osFullName)
      ]
      | map(select(length>0))
      | join(" ")
    ) as $h
    | ($h | contains("windows") or test("(^|[^a-z])win"))
  ' "${manifest}" >/dev/null 2>&1
}

v2k_manifest_get_disk_count() { jq -r '.disks|length' "$1"; }

v2k_manifest_get_disk_field() {
  local manifest="$1" idx="$2" jq_expr="$3"
  jq -r ".disks[${idx}]${jq_expr}" "${manifest}"
}

v2k_manifest_set_disk_cbt() {
  local manifest="$1" idx="$2" enabled="$3" base_change_id="$4" last_change_id="$5"
  local tmp
  tmp="$(mktemp)"
  jq --argjson idx "${idx}" --argjson enabled "${enabled}" --arg base "${base_change_id}" --arg last "${last_change_id}" \
    '.disks[$idx].cbt.enabled=$enabled
     | .disks[$idx].cbt.base_change_id=$base
     | .disks[$idx].cbt.last_change_id=$last' "${manifest}" > "${tmp}"
  mv "${tmp}" "${manifest}"
}

v2k_manifest_get_disk_base_change_id() {
  local manifest="$1" idx="$2"
  jq -r ".disks[${idx}].cbt.base_change_id // empty" "${manifest}"
}

v2k_manifest_get_disk_last_change_id() {
  local manifest="$1" idx="$2"
  jq -r ".disks[${idx}].cbt.last_change_id // empty" "${manifest}"
}

v2k_manifest_set_disk_base_change_id() {
  local manifest="$1" idx="$2" base_change_id="$3"
  local tmp
  tmp="$(mktemp)"
  jq --argjson idx "${idx}" --arg base "${base_change_id}" \
    '.disks[$idx].cbt.base_change_id=$base' "${manifest}" > "${tmp}"
  mv "${tmp}" "${manifest}"
}

v2k_manifest_set_disk_last_change_id() {
  local manifest="$1" idx="$2" last_change_id="$3"
  local tmp
  tmp="$(mktemp)"
  jq --argjson idx "${idx}" --arg last "${last_change_id}" \
    '.disks[$idx].cbt.last_change_id=$last' "${manifest}" > "${tmp}"
  mv "${tmp}" "${manifest}"
}

# After a successful incremental/final patch, atomically advance CBT changeIds
# and persist the coverage record that authorized the advancement.
# - If base_change_id is empty or "*", set it to prev_last_change_id (the baseline for deltas).
# - Always set last_change_id to new_last_change_id.
# - Never publish a new changeId separately from its verified coverage metadata.
v2k_manifest_advance_cbt_change_ids() {
  local manifest="$1" idx="$2" prev_last_change_id="$3" new_last_change_id="$4"
  local coverage_json="${5:-null}"
  local tmp

  if [[ -z "${new_last_change_id}" || "${new_last_change_id}" == "null" ]]; then
    return 0
  fi

  tmp="$(mktemp)"
  jq \
    --argjson idx "${idx}" \
    --arg prev "${prev_last_change_id}" \
    --arg new "${new_last_change_id}" \
    --argjson coverage "${coverage_json}" '
      .disks[$idx].cbt = (.disks[$idx].cbt // {})
      | if (
          ((.disks[$idx].cbt.base_change_id // "") == "")
          or ((.disks[$idx].cbt.base_change_id // "") == "null")
          or ((.disks[$idx].cbt.base_change_id // "") == "*")
        ) and ($prev != "") and ($prev != "null") and ($prev != "*")
        then .disks[$idx].cbt.base_change_id = $prev
        else .
        end
      | .disks[$idx].cbt.last_change_id = $new
      | if $coverage == null
        then .
        else .disks[$idx].cbt.last_coverage = $coverage
        end
    ' "${manifest}" > "${tmp}" && mv "${tmp}" "${manifest}"
}

# Ensure CBT changeId fields are normalized for all CBT-enabled disks.
# IMPORTANT:
# - Never auto-initialize changeId to "*".
# - If one side exists, mirror it.
# - If both are empty, keep them empty (baseline not established yet).
v2k_manifest_ensure_cbt_change_ids() {
  local manifest="$1"
  local count i enabled base last
  count="$(jq -r '.disks|length' "${manifest}")"
  for ((i=0;i<count;i++)); do
    enabled="$(jq -r ".disks[$i].cbt.enabled // false" "${manifest}")"
    [[ "${enabled}" == "true" ]] || continue

    base="$(v2k_manifest_get_disk_base_change_id "${manifest}" "${i}")"
    last="$(v2k_manifest_get_disk_last_change_id "${manifest}" "${i}")"

    # If base is empty but last exists, mirror last -> base
    if [[ -z "${base}" || "${base}" == "null" ]]; then
      if [[ -n "${last}" && "${last}" != "null" ]]; then
        v2k_manifest_set_disk_base_change_id "${manifest}" "${i}" "${last}"
        base="${last}"
      fi
    fi

    # If last is empty but base exists, mirror base -> last
    if [[ -z "${last}" || "${last}" == "null" ]]; then
      if [[ -n "${base}" && "${base}" != "null" ]]; then
        v2k_manifest_set_disk_last_change_id "${manifest}" "${i}" "${base}"
      fi
    fi
  done
}

v2k_manifest_inc_incr_seq() {
  local manifest="$1" idx="$2"
  local tmp
  tmp="$(mktemp)"
  jq --argjson idx "${idx}" \
    '.disks[$idx].transfer.incr_seq += 1' "${manifest}" > "${tmp}"
  mv "${tmp}" "${manifest}"
}

v2k_manifest_set_disk_metric_incr() {
  local manifest="$1" idx="$2" bytes="$3" areas="$4"
  local tmp
  tmp="$(mktemp)"
  jq --argjson idx "${idx}" --argjson bytes "${bytes}" --argjson areas "${areas}" \
    '.disks[$idx].metrics.incr_bytes_written += $bytes
     | .disks[$idx].metrics.incr_areas += $areas' "${manifest}" > "${tmp}"
  mv "${tmp}" "${manifest}"
}

# Commit all successful incremental/final observability together with the CBT
# state that authorizes the next delta. A failed manifest write therefore
# cannot expose a new changeId without its matching counters and timestamp.
v2k_manifest_record_patch_success() {
  local manifest="$1"
  local idx="$2"
  local which="$3"
  local prev_last_change_id="$4"
  local new_last_change_id="$5"
  local coverage_json="${6:-null}"
  local bytes="${7:-0}"
  local areas="${8:-0}"
  local ts tmp

  case "${which}" in
    incr|final) ;;
    *)
      echo "Invalid patch success phase: ${which}" >&2
      return 2
      ;;
  esac
  [[ "${idx}" =~ ^[0-9]+$ ]] || return 2
  [[ "${bytes}" =~ ^[0-9]+$ ]] || return 2
  [[ "${areas}" =~ ^[0-9]+$ ]] || return 2
  if ! printf '%s' "${coverage_json}" | jq -e \
      'type == "object" or . == null' >/dev/null 2>&1; then
    return 2
  fi

  ts="$(v2k_manifest_now)"
  tmp="$(mktemp "${manifest}.tmp.XXXXXX")"
  chmod 600 "${tmp}" 2>/dev/null || true
  if ! jq \
      --argjson idx "${idx}" \
      --arg which "${which}" \
      --arg prev "${prev_last_change_id}" \
      --arg new "${new_last_change_id}" \
      --argjson coverage "${coverage_json}" \
      --argjson bytes "${bytes}" \
      --argjson areas "${areas}" \
      --arg ts "${ts}" '
        .disks[$idx].cbt = (.disks[$idx].cbt // {})
        | if (
            ((.disks[$idx].cbt.base_change_id // "") == "")
            or ((.disks[$idx].cbt.base_change_id // "") == "null")
            or ((.disks[$idx].cbt.base_change_id // "") == "*")
          ) and ($prev != "") and ($prev != "null") and ($prev != "*")
          then .disks[$idx].cbt.base_change_id = $prev
          else .
          end
        | if ($new != "") and ($new != "null")
          then .disks[$idx].cbt.last_change_id = $new
          else .
          end
        | if $coverage == null
          then .
          else .disks[$idx].cbt.last_coverage = $coverage
          end
        | .disks[$idx].metrics = (.disks[$idx].metrics // {})
        | .disks[$idx].metrics.incr_bytes_written =
            ((.disks[$idx].metrics.incr_bytes_written // 0) + $bytes)
        | .disks[$idx].metrics.incr_areas =
            ((.disks[$idx].metrics.incr_areas // 0) + $areas)
        | .disks[$idx].transfer = (.disks[$idx].transfer // {})
        | .disks[$idx].transfer.incr_seq =
            ((.disks[$idx].transfer.incr_seq // 0) + 1)
        | .disks[$idx].transfer.last_synced_at = $ts
        | .disks[$idx].transfer.last_sync = {
            phase:$which,
            bytes_written:$bytes,
            areas:$areas,
            ts:$ts
          }
      ' "${manifest}" > "${tmp}"; then
    rm -f "${tmp}" >/dev/null 2>&1 || true
    return 1
  fi
  mv -f "${tmp}" "${manifest}"
}

v2k_manifest_mark_base_done() {
  local manifest="$1" idx="$2" logical_bytes="${3:-0}"
  local ts tmp

  [[ "${idx}" =~ ^[0-9]+$ ]] || return 2
  [[ "${logical_bytes}" =~ ^[0-9]+$ ]] || return 2
  ts="$(v2k_manifest_now)"
  tmp="$(mktemp "${manifest}.tmp.XXXXXX")"
  chmod 600 "${tmp}" 2>/dev/null || true
  if ! jq \
      --argjson idx "${idx}" \
      --argjson bytes "${logical_bytes}" \
      --arg ts "${ts}" '
        .disks[$idx].transfer = (.disks[$idx].transfer // {})
        | .disks[$idx].transfer.base_done = true
        | .disks[$idx].transfer.last_synced_at = $ts
        | .disks[$idx].transfer.last_sync = {
            phase:"base",
            bytes_written:$bytes,
            areas:0,
            ts:$ts
          }
        | .disks[$idx].metrics = (.disks[$idx].metrics // {})
        | .disks[$idx].metrics.base_bytes_written = $bytes
      ' "${manifest}" > "${tmp}"; then
    rm -f "${tmp}" >/dev/null 2>&1 || true
    return 1
  fi
  mv -f "${tmp}" "${manifest}"
}

v2k_manifest_record_sync_failure() {
  local manifest="$1"
  local which="$2"
  local idx="$3"
  local code="$4"
  local reason="$5"
  local details_json="${6-}"
  local ts tmp

  [[ -n "${details_json}" ]] || details_json='{}'
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if ! printf '%s' "${details_json}" | jq -e 'type == "object"' >/dev/null 2>&1; then
    details_json='{}'
  fi
  tmp="$(mktemp "${manifest}.tmp.XXXXXX")"
  chmod 600 "${tmp}" 2>/dev/null || true
  if ! jq \
      --arg which "${which}" \
      --argjson idx "${idx}" \
      --argjson code "${code}" \
      --arg reason "${reason}" \
      --arg ts "${ts}" \
      --argjson details "${details_json}" \
      '
        .runtime = (.runtime // {})
        | .runtime.sync_issues = (.runtime.sync_issues // [])
        | .runtime.sync_issues += [{
            which:$which,
            disk_index:$idx,
            code:$code,
            reason:$reason,
            ts:$ts,
            details:$details
          }]
        | .runtime.last_error = {
            code:$code,
            reason:$reason,
            ts:$ts
          }
        | .disks[$idx].transfer.base_done = false
        | .disks[$idx].transfer.last_error = {
            code:$code,
            reason:$reason,
            ts:$ts,
            details:$details
          }
      ' "${manifest}" > "${tmp}"; then
    rm -f "${tmp}" >/dev/null 2>&1 || true
    return 1
  fi
  mv -f "${tmp}" "${manifest}"
}

v2k_manifest_status_summary() {
  local manifest="$1" events="${2:-}"
  local msum
  msum="$(jq -c '
    # runtime.sync_issues는 engine.sh가 incr/final guard에서 기록(제품 관측용)
    (.runtime // {}) as $rt
    | ($rt.sync_issues // []) as $issues
    | {
        run:.run,
        vm:.source.vm,
        compat:(.source.compat // {}),
        target:{storage:.target.storage.type,format:.target.format,
          preallocation:(if .target.storage.type == "file" then (.target.storage.preallocation // "off") else null end),
          preallocation_source:(.target.storage.preallocation_source // "legacy")},
        phases:.phases,
        disks:(.disks|map({
          disk_id:.disk_id,
          target:.transfer.target_path,
          base_done:.transfer.base_done,
          incr_seq:.transfer.incr_seq,
          last_synced_at:(.transfer.last_synced_at // ""),
          last_sync:(.transfer.last_sync // null),
          base_bytes_written:(.metrics.base_bytes_written // 0),
          incr_bytes_written:(.metrics.incr_bytes_written // 0),
          incr_areas:(.metrics.incr_areas // 0),
          cbt_enabled:.cbt.enabled,
          base_change_id:(.cbt.base_change_id // ""),
          last_change_id:(.cbt.last_change_id // ""),
          last_coverage:(.cbt.last_coverage // null)
        })),

        # ---- Status observability additions ----
        runtime:{
          split:{
            phase1:(
              (.phases["split.phase1"] // {}) as $phase_view
              | ($rt.split.phase1 // {}) as $runtime_view
              | {
                  done:(
                    $phase_view.done
                    // $runtime_view.done
                    // false
                  ),
                  ts:(
                    if (($phase_view.ts // "") | length) > 0
                    then $phase_view.ts
                    else ($runtime_view.ts // "")
                    end
                  )
                }
            ),
            phase2:(
              (.phases["split.phase2"] // {}) as $phase_view
              | ($rt.split.phase2 // {}) as $runtime_view
              | {
                  done:(
                    $phase_view.done
                    // $runtime_view.done
                    // false
                  ),
                  ts:(
                    if (($phase_view.ts // "") | length) > 0
                    then $phase_view.ts
                    else ($runtime_view.ts // "")
                    end
                  )
                }
            )
          },
          sync_issues:$issues,
          last_sync_issue:(if ($issues|length) > 0 then $issues[-1] else null end)
        },

        # 사람이 보기 쉬운 "상태 요약 힌트" (UI/CLI 공통 사용)
        hints:{
          has_sync_issues:(($issues|length) > 0),
          last_issue_code:(if ($issues|length) > 0 then ($issues[-1].code // null) else null end),
          last_issue_reason:(if ($issues|length) > 0 then ($issues[-1].reason // "") else "" end)
        }
      }
  ' "${manifest}")"
  if [[ -n "${events}" && -f "${events}" ]]; then
    local tail
    tail="$(tail -n 20 "${events}" | jq -s '.' 2>/dev/null || echo '[]')"
    printf '{"manifest":%s,"events_tail":%s}\n' "${msum}" "${tail}"
  else
    printf '{"manifest":%s,"events_tail":[]}\n' "${msum}"
  fi
}

v2k_manifest_fetch_and_save_base_change_ids() {
  local manifest="$1" py_script="$2"
  local count i disk_id device_key vm_name snap_name json_out new_id source rc err_file err detail
  local missing=0

  # Python 스크립트 실행을 위한 환경변수 설정 (govc 환경변수 사용)
  export VCENTER_HOST="${GOVC_URL:?missing GOVC_URL}"
  export VCENTER_USER="${GOVC_USERNAME:?missing GOVC_USERNAME}"
  export VCENTER_PASS="${GOVC_PASSWORD:?missing GOVC_PASSWORD}"
  export VCENTER_INSECURE="${GOVC_INSECURE:-1}"

  vm_name="$(v2k_manifest_get_vm_name "${manifest}")"
  count="$(jq -r '.disks|length' "${manifest}")"

  # Base 스냅샷 이름 조회
  snap_name="$(jq -r ".disks[0].snapshots.base.name" "${manifest}")"

  for ((i=0;i<count;i++)); do
    disk_id="$(jq -r ".disks[$i].disk_id" "${manifest}")"
    device_key="$(jq -r ".disks[$i].device_key // empty" "${manifest}")"
    
    # --change-id "*"를 넘겨 현재 시점의 Change ID(new_change_id)만 받아온다.
    err_file="$(mktemp)"
    json_out=""
    local -a selector_args=(
      --vm "${vm_name}"
      --snapshot "${snap_name}"
      --disk-id "${disk_id}"
      --change-id "*"
    )
    if [[ -n "${device_key}" && "${device_key}" != "null" ]]; then
      selector_args+=(--device-key "${device_key}")
    fi
    if json_out="$(v2k_python "${py_script}" "${selector_args[@]}" 2>"${err_file}")"; then
      rc=0
    else
      rc=$?
    fi
    err="$(cat "${err_file}" 2>/dev/null || true)"
    rm -f "${err_file}"
    new_id="$(echo "${json_out}" | jq -r '.new_change_id // empty' 2>/dev/null || true)"
    source="$(echo "${json_out}" | jq -r '.change_id_source // empty' 2>/dev/null || true)"

    if [[ "${rc}" -eq 0 && -n "${new_id}" && "${new_id}" != "null" ]]; then
      # 조회한 ID를 last_change_id로 저장 (다음 incr의 기준선으로 사용)
      v2k_manifest_set_disk_last_change_id "${manifest}" "${i}" "${new_id}"
      if declare -F v2k_event >/dev/null 2>&1; then
        detail="$(jq -n --arg disk_id "${disk_id}" --arg device_key "${device_key}" --arg source "${source:-unknown}" \
          '{disk_id:$disk_id,device_key:$device_key,source:$source}')"
        v2k_event INFO "sync.base" "${disk_id}" "cbt_base_change_id_saved" "${detail}"
      fi
    else
      missing=1
      if declare -F v2k_event >/dev/null 2>&1; then
        detail="$(jq -n --arg disk_id "${disk_id}" --arg device_key "${device_key}" --argjson code "${rc:-0}" --arg stderr "${err}" \
          '{disk_id:$disk_id,device_key:$device_key,code:$code,stderr:$stderr,action:"stop_before_base"}')"
        v2k_event ERROR "sync.base" "${disk_id}" "cbt_base_change_id_missing" "${detail}"
      fi
      detail="$(jq -n --arg disk_id "${disk_id}" --arg device_key "${device_key}" --arg stderr "${err}" \
        '{disk_id:$disk_id,device_key:$device_key,action:"stop_before_base",stderr:$stderr}')"
      if declare -F v2k_manifest_record_sync_failure >/dev/null 2>&1; then
        v2k_manifest_record_sync_failure \
          "${manifest}" "base" "${i}" 44 \
          "cbt_base_change_id_missing" "${detail}" || true
      elif declare -F v2k_manifest_append_sync_issue >/dev/null 2>&1; then
        v2k_manifest_append_sync_issue "base" 44 "cbt_base_change_id_missing" "${detail}" || true
      fi
    fi
  done

  if [[ "${missing}" -ne 0 ]]; then
    return 44
  fi
}
