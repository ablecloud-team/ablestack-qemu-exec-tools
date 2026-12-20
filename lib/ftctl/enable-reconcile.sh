#!/usr/bin/env bash
# Install-time only. Never start a second reconcile loop or unmask a unit.
set -euo pipefail
timer=ablestack-vm-ftctl.timer
if [[ -d /run/systemd/system ]]; then
  systemctl daemon-reload
fi
for unit in "$timer" ablestack-vm-ftctl.service; do
  case "$(systemctl is-enabled "$unit" || true)" in
    masked|masked-runtime)
      echo "WARNING: $unit is masked. Automatic FT reconciliation is unavailable." >&2
      exit 0 ;;
  esac
done
# Offline images need the persistent link, but have no running manager.
systemctl enable "$timer"
[[ "$(systemctl is-enabled "$timer")" == enabled ]]
if [[ -d /run/systemd/system ]]; then
  systemctl start "$timer"
  systemctl is-active --quiet "$timer"
fi
