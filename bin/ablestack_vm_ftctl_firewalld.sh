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

CONFIG_PATH="${FTCTL_CONFIG_PATH:-/etc/ablestack/ablestack-vm-ftctl.conf}"
SERVICE_NAME="ablestack-vm-ftctl-remote-nbd"
SERVICE_DIR="${FTCTL_FIREWALLD_SERVICE_DIR:-/etc/firewalld/services}"
SERVICE_PATH="${SERVICE_DIR}/${SERVICE_NAME}.xml"
ACTION="${1-apply}"

FTCTL_REMOTE_NBD_PORT_BASE="10809"
FTCTL_REMOTE_NBD_PORT_COUNT="64"
FTCTL_XCOLO_PROXY_PORT="9000"
FTCTL_XCOLO_MIGRATE_PORT="9998"
FTCTL_XCOLO_MIRROR_PORT="9003"
FTCTL_XCOLO_COMPARE_PORT="9004"
FTCTL_XCOLO_AUTO_PORT_BASE="9100"
FTCTL_XCOLO_AUTO_PORT_COUNT="160"
FTCTL_XCOLO_AUTO_MIGRATE_PORT_BASE="9198"
FTCTL_XCOLO_AUTO_MIGRATE_PORT_COUNT="16"
FTCTL_REMOTE_NBD_AUTO_PORT_BASE="11809"
FTCTL_REMOTE_NBD_AUTO_PORT_COUNT="16"

if [[ -f "${CONFIG_PATH}" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "${CONFIG_PATH}"
  set +a
fi

range_end=$((FTCTL_REMOTE_NBD_PORT_BASE + FTCTL_REMOTE_NBD_PORT_COUNT - 1))
xcolo_auto_range_end=$((FTCTL_XCOLO_AUTO_PORT_BASE + FTCTL_XCOLO_AUTO_PORT_COUNT - 1))
xcolo_auto_migrate_range_end=$((FTCTL_XCOLO_AUTO_MIGRATE_PORT_BASE + FTCTL_XCOLO_AUTO_MIGRATE_PORT_COUNT - 1))
remote_nbd_auto_range_end=$((FTCTL_REMOTE_NBD_AUTO_PORT_BASE + FTCTL_REMOTE_NBD_AUTO_PORT_COUNT - 1))

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
helper="${here}/../lib/ablestack-qemu-exec-tools/ftctl/firewall_service.py"
if [[ ! -f "${helper}" ]]; then
  helper="${here}/../lib/ftctl/firewall_service.py"
fi

exec python3 "${helper}" "${ACTION}" "${SERVICE_PATH}" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<service>
  <short>ABLESTACK VM FTCTL</short>
  <description>Remote NBD export range and x-colo control/migrate ports for ABLESTACK VM FTCTL.</description>
  <port protocol="tcp" port="${FTCTL_XCOLO_PROXY_PORT}"/>
  <port protocol="tcp" port="${FTCTL_XCOLO_MIGRATE_PORT}"/>
  <port protocol="tcp" port="${FTCTL_XCOLO_MIRROR_PORT}"/>
  <port protocol="tcp" port="${FTCTL_XCOLO_COMPARE_PORT}"/>
  <port protocol="tcp" port="${FTCTL_REMOTE_NBD_PORT_BASE}-${range_end}"/>
  <port protocol="tcp" port="${FTCTL_XCOLO_AUTO_PORT_BASE}-${xcolo_auto_range_end}"/>
  <port protocol="tcp" port="${FTCTL_XCOLO_AUTO_MIGRATE_PORT_BASE}-${xcolo_auto_migrate_range_end}"/>
  <port protocol="tcp" port="${FTCTL_REMOTE_NBD_AUTO_PORT_BASE}-${remote_nbd_auto_range_end}"/>
</service>
EOF
