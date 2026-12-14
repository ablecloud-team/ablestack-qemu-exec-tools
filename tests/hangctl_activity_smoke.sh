#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
source "$repo/lib/hangctl/activity.sh"
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
vm='i-2-81-VM'
uuid=00000000-1234-1234-1234-012345678901
identity=$uuid:42:777
HANGCTL_STATE_DIR=$root/cache
cache=$HANGCTL_STATE_DIR/$vm.activity
run=$root/run/libvirt/qemu
xml=$run/$vm.xml
proc=$root/proc
sys=$root/sys
dev=$root/dev
mkdir -p "$sys/dev/block" "$run" "$proc"/{sys/kernel/random,42/{fd,fdinfo},self} "$dev/rbd/rbd" "$HANGCTL_STATE_DIR"
printf 'Dirty: 12345 kB\nWriteback: 456 kB\n' > "$proc/meminfo"
echo "$uuid" > "$proc/sys/kernel/random/boot_id"
echo '1 2 0:42 / /' > "$proc/self/mountinfo"
echo 42 > "$run/$vm.pid"
printf '42 (qemu-kvm) S %s 777 0\n' "$(seq -s ' ' 1 18)" > "$proc/42/stat"

# Redirect the production parser into a fixture tree. The only per-device mock
# replaces stat(2) on privileged block nodes with fixture major:minor pairs.
hangctl__activity_run() {
  python3 -I -c '
import sys
from pathlib import Path
root = Path(sys.argv.pop())
source = sys.stdin.read().rsplit("main(*sys.argv[1:])", 1)[0]
exec(compile(source, "activity.sh", "exec"))
ROOT, PROC, SYS, RUNTIME = root, root/"proc", root/"sys", root/"run/libvirt/qemu"
def devno(path):
    device = path.resolve()
    if device.parent == Path("/dev"):
        device = root/"dev"/device.name
    return device.read_text().strip()
main(*sys.argv[1:])
' "$@" "$root"
}
virsh() { echo forbidden >> "$root/calls"; return 143; }
hangctl_virsh() { virsh; }
hangctl_probe_qmp_query_status() { virsh; }

echo "<domstatus pid='42'><domain><name>$vm</name><uuid>$uuid</uuid><devices>" > "$xml"
for i in 1 2; do
  tap=$sys/class/net/vnet$i
  disk=$sys/class/block/rbd$i
  meta=$sys/bus/rbd/devices/$i
  mkdir -p "$tap/statistics" "$disk/holders" "$meta"
  echo "$i" > "$tap/ifindex"
  echo '0x1002' > "$tap/tun_flags"
  echo "fe:01:02:03:04:0$i" > "$tap/address"
  ln -s ../br1 "$tap/master"
  ln -s /dev/net/tun "$proc/42/fd/$i"
  echo "iff: vnet$i" > "$proc/42/fdinfo/$i"
  for k in rx_packets rx_bytes tx_packets tx_bytes rx_dropped tx_dropped; do
    echo 10 > "$tap/statistics/$k"
  done
  echo "252:$i" > "$dev/rbd$i"
  ln -s "../../rbd$i" "$dev/rbd/rbd/image$i"
  ln -s "/dev/rbd$i" "$proc/42/fd/1$i"
  echo "252:$i" > "$disk/dev"
  echo "$i" > "$disk/diskseq"
  ln -s "$disk" "$sys/dev/block/252:$i"
  echo "$uuid" > "$meta/cluster_fsid"
  echo '11 0 32 0 45 0 64 0 0 0 8' > "$disk/stat"
  echo image$i > "$meta/name"
  echo rbd > "$meta/pool"
  echo opaque$i > "$meta/image_id"
  mode=writeback
  if (( i == 2 )); then mode=none; fi
  cat >> "$xml" <<XML
<interface type="bridge"><source bridge="br1"/><target dev="vnet$i"/><mac address="02:01:02:03:04:0$i"/></interface>
<disk type="block" device="disk"><source dev="/dev/rbd/rbd/image$i"/><target dev="vd$i"/><serial>serial$i</serial><driver cache="$mode"/></disk>
XML
done
echo '<disk type="file" device="cdrom"/><secret>not-for-cache</secret></devices></domain></domstatus>' >> "$xml"

check() {
  hangctl_sample_activity "$vm" "$identity" > "$root/output"
  if [[ "$HANGCTL_NET_STATE $HANGCTL_DISK_STATE $HANGCTL_DISK_AUX" != "$1" ||
        "$HANGCTL_ACTIVITY_DETAIL" != *"${2-}"* ]]; then
    echo "expected $* got $HANGCTL_NET_STATE $HANGCTL_DISK_STATE $HANGCTL_DISK_AUX $HANGCTL_ACTIVITY_DETAIL" >&2
    exit 1
  fi
  [[ ! -s "$root/output" && ! -e "$root/calls" ]]
  [[ "$HANGCTL_ACTIVITY_DETAIL" =~ ^[a-zA-Z0-9_\ =]+$ ]]
}
check 'UNKNOWN UNKNOWN 0' net_reason=baseline
[[ $(stat -c %a "$cache") == 600 ]]
! grep -Eq 'not-for-cache|/dev/rbd|serial1|image2' "$cache"
[[ "$HANGCTL_IO_STATE" == UNKNOWN && "$HANGCTL_POOL_ID" =~ ^[a-f0-9]{16}$ ]]
pool=$HANGCTL_POOL_ID
check 'NO_PROGRESS NO_PROGRESS 0' disk_writeback=1
[[ "$HANGCTL_IO_STATE" == OK && "$HANGCTL_ACTIVITY_DETAIL" == *'host_dirty_kib=12345 host_writeback_kib=456'* ]]
echo 88 > "$tap/statistics/tx_packets"
echo 33 > "$tap/statistics/tx_dropped"
check 'NO_PROGRESS NO_PROGRESS 0' net_tx_dropped=23
echo 14 > "$tap/statistics/rx_packets"
echo 90 > "$tap/statistics/rx_bytes"
echo '11 0 32 0 46 0 72 0 0 0 9' > "$sys/class/block/rbd1/stat"
check 'PROGRESS PROGRESS 1' disk_write_bytes=4096
echo '11 0 32 0 46 0 72 0 0 0 9' > "$disk/stat"
check 'NO_PROGRESS PROGRESS 0' disk_write_ops=1
echo '12 0 40 0 46 0 72 0 0 0 9' > "$sys/class/block/rbd1/stat"
check 'NO_PROGRESS PROGRESS 0' disk_read_bytes=4096

# Sustained outstanding work on one KRBD, completions on the other.
echo '11 0 32 0 46 0 72 0 2 1 10' > "$disk/stat"
check 'NO_PROGRESS NO_PROGRESS 0' disk_inflight=2
echo '11 0 32 0 46 0 72 0 2 3 20' > "$disk/stat"
echo '13 0 41 11 46 0 72 0 0 0 9' > "$sys/class/block/rbd1/stat"
check 'NO_PROGRESS PROGRESS 0' disk_queue_ms=10
[[ "$HANGCTL_IO_STATE" == STALLED && "$HANGCTL_POOL_ID" == "$pool" ]]
[[ "$HANGCTL_ACTIVITY_DETAIL" == *'disk_await_ms=11'* ]]
echo '12 0 40 12 46 0 72 0 0 4 30' > "$disk/stat"
check 'NO_PROGRESS PROGRESS 0' disk_inflight=0
[[ "$HANGCTL_IO_STATE" == OK ]]
echo 11111111-1234-1234-1234-012345678901 > "$meta/cluster_fsid"
check 'NO_PROGRESS UNKNOWN 0' mapping_changed
[[ "$HANGCTL_POOL_ID" == none && "$HANGCTL_IO_STATE" == UNKNOWN ]]
echo "$uuid" > "$meta/cluster_fsid"
check 'NO_PROGRESS UNKNOWN 0' mapping_changed

echo 1 > "$tap/statistics/rx_packets"
check 'UNKNOWN NO_PROGRESS 0' counter_reset
echo 3 > "$tap/ifindex"
echo 20 > "$tap/statistics/rx_packets"
echo 200 > "$tap/statistics/rx_bytes"
echo 3 > "$disk/diskseq"
check 'UNKNOWN UNKNOWN 0' mapping_changed
echo replaced > "$meta/image_id"
check 'NO_PROGRESS UNKNOWN 0' mapping_changed
sed -i 's/serial1/other/' "$xml"
check 'NO_PROGRESS UNKNOWN 0' mapping_changed
echo unknown > "$meta/name"
check 'NO_PROGRESS UNKNOWN 0'
echo image2 > "$meta/name"
check 'NO_PROGRESS UNKNOWN 0' disk_reason=baseline
echo '1 0 10 0 1 0 10 0 0 0 9' > "$disk/stat"
check 'NO_PROGRESS UNKNOWN 0' counter_reset
rm "$tap/statistics/rx_bytes"
check 'UNKNOWN NO_PROGRESS 0' net_reason=mapping_or_read_error
echo 250 > "$tap/statistics/rx_bytes"
check 'UNKNOWN NO_PROGRESS 0' net_reason=baseline
sed -i 's/<serial>serial2/<shareable\/><serial>serial2/' "$xml"
check 'NO_PROGRESS UNKNOWN 0' mapping_changed
echo '2 0 11 0 1 0 10 0 0 0 9' > "$disk/stat"
check 'NO_PROGRESS UNKNOWN 1' disk_reason=shared
[[ "$HANGCTL_IO_STATE" == UNKNOWN ]]
sed -i 's/<shareable\/>//' "$xml"
check 'NO_PROGRESS UNKNOWN 0' mapping_changed
mkdir -p "$proc/54/fd"
echo 54 > "$run/other.pid"
ln -s "/dev/rbd1" "$proc/54/fd/3"
check 'NO_PROGRESS UNKNOWN 0' mapping_changed
check 'NO_PROGRESS UNKNOWN 0' disk_reason=shared
rm "$run/other.pid"
check 'NO_PROGRESS UNKNOWN 0' mapping_changed
sed -i 's/777/888/' "$proc/42/stat"
identity=$uuid:42:888
check 'UNKNOWN UNKNOWN 0' generation_changed
echo 00000000-1234-1234-1234-012345678999 > "$proc/sys/kernel/random/boot_id"
check 'UNKNOWN UNKNOWN 0' generation_changed
sed -i -E 's/"ms":[0-9]+/"ms":1/' "$cache"
check 'UNKNOWN UNKNOWN 0' sample_gap
sed -i 's/type="block"/type="file"/g' "$xml"
check 'NO_PROGRESS UNSUPPORTED 0'
sed -i 's/02:01:02:03:04:01/02:03:04:05:06:07/' "$xml"
check 'UNKNOWN UNSUPPORTED 0' mapping_changed
sed -i 's/br1/br2/g' "$xml"
check 'UNKNOWN UNSUPPORTED 0' mapping_or_read_error
echo '<domstatus>' > "$xml"
check 'UNKNOWN UNKNOWN 0' sample_failed
[[ ! -e "$cache" ]]
echo 'PASS independent activity, device identity, buffered/shared attribution and resets'
