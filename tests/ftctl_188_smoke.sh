#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source lib/ftctl/xcolo.sh
ftctl_xcolo_primary_listen_host() { echo 127.0.0.1; }
p=$(ftctl_xcolo_build_primary_qemu_args)
s=$(ftctl_xcolo_build_secondary_qemu_args)
p=$(ftctl_xcolo_qemu_args_append '-blockdev;primary' "$p")
s=$(ftctl_xcolo_secondary_args_with_disk_graph "$s" '-blockdev;secondary')
[[ $p == '-blockdev;primary;-S;'* && $p == *'colo-compare,'* ]]
[[ $s == *'filter-rewriter,'*';-blockdev;secondary;-incoming;defer' ]]
for args in "$p" "$s"; do
  for device in net scsi balloon serial; do
    [[ $(grep -Fo -- "-global;virtio-$device-pci.ioeventfd=off;" <<<"$args" | wc -l) == 1 ]]
  done
done
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export log="$tmp/log" PATH="$tmp:$PATH"
cat >"$tmp/systemctl" <<'MOCK'
#!/usr/bin/env bash
echo "$*" >>"$log"
case "$1" in
  is-enabled)
    if [[ $2 == "$MASK" ]]; then echo masked; exit 1; fi
    if [[ $2 == *.service ]]; then echo static; exit 0; fi
    if grep -q '^enable ' "$log"; then echo enabled; else echo disabled; exit 1; fi ;;
  is-active) exit "$FAIL" ;;
esac
MOCK
chmod +x "$tmp/systemctl"
sed "s|/run/systemd/system|$tmp/live|g" lib/ftctl/enable-reconcile.sh >"$tmp/run"
export MASK='' FAIL=0
bash "$tmp/run"
grep -qx 'enable ablestack-vm-ftctl.timer' "$log"
if grep -q '^start ' "$log"; then exit 1; fi
mkdir "$tmp/live"
bash "$tmp/run"
grep -qx 'start ablestack-vm-ftctl.timer' "$log"
for MASK in ablestack-vm-ftctl.timer ablestack-vm-ftctl.service; do
  : >"$log"
  bash "$tmp/run"
  if grep -Eq '^(enable|start) ' "$log"; then exit 1; fi
done
if MASK='' FAIL=1 bash "$tmp/run"; then exit 1; fi
echo 'PASS: COLO pair flags, disk and incoming order, offline, upgrade, masks, inactive timer'
