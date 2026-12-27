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

# Executed by virt-customize inside the libguestfs appliance, never on the host.
[[ "${FTCTL_IN_APPLIANCE:-}" == 1 ]] || exit 47
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
test -s /etc/os-release
if awk '$2 == "/boot" { found=1 } END { exit !found }' /etc/fstab; then
    # Never install a kernel image into a shadow directory on the root LV.
    test "$(stat -c %d /boot)" != "$(stat -c %d /)"
fi
kernel=$(for file in /boot/vmlinuz-*; do
    version=${file#/boot/vmlinuz-}
    case "$version" in ""|*rescue*|*[!a-zA-Z0-9._+~-]*) continue ;; esac
    if test -s "$file" && test -d "/lib/modules/$version"; then
        printf '%s\n' "$version"
    fi
done | sort -V | tail -1)
test -n "$kernel" || { echo 'No installed guest kernel matches /boot' >&2; exit 82; }
echo "Preparing guest kernel $kernel"
drivers='virtio_pci virtio_scsi virtio_blk scsi_mod dm_mod'
mkdir -p /etc/modules-load.d
printf '%s\n' $drivers > /etc/modules-load.d/ablestack-v2k-virtio.conf
devices=/etc/lvm/devices/system.devices
saved=
tmp=$(mktemp -d /boot/.ftctl-guest.XXXXXXXX)
cleanup() {
    rm -f "$tmp/image" "$tmp/list"
    rmdir "$tmp"
    if test -n "$saved"; then mv -- "$saved" "$devices"; fi
}
trap cleanup EXIT
if test -s "$devices"; then
    backup=$(mktemp "$devices.v2k-backup.XXXXXXXX")
    mv -- "$devices" "$backup"
    saved=$backup
fi
if command -v update-initramfs >/dev/null && test -e /etc/debian_version; then
    dest="/boot/initrd.img-$kernel"
    for driver in $drivers; do
        grep -qxF "$driver" /etc/initramfs-tools/modules || echo "$driver" >> /etc/initramfs-tools/modules
    done
    mkinitramfs -o "$tmp/image" "$kernel"
    lsinitramfs "$tmp/image" > "$tmp/list"
else
    dest="/boot/initramfs-$kernel.img"
    mkdir -p /etc/dracut.conf.d
    printf 'hostonly="no"\nlvmconf="no"\nadd_drivers+=" %s "\n' "$drivers" > /etc/dracut.conf.d/99-ablestack-v2k-virtio.conf
    if command -v lvm >/dev/null; then echo 'add_dracutmodules+=" lvm "' >> /etc/dracut.conf.d/99-ablestack-v2k-virtio.conf; fi
    dracut -f --no-hostonly --fstab --kver "$kernel" "$tmp/image"
    lsinitrd "$tmp/image" > "$tmp/list"
fi
test -s "$tmp/image"
for mod in virtio_scsi virtio_blk virtio_pci; do
    grep -Eq "/${mod}[.]ko([.]|[[:space:]]|$)" "$tmp/list" ||
        grep -Eq "/${mod}[.]ko$" "/lib/modules/$kernel/modules.builtin" ||
        { echo "Missing guest module $mod" >&2; exit 85; }
done
if test -n "$saved" || grep -Eq '^/dev/(mapper/|[^/]+/[^/]+[[:space:]])' /etc/fstab; then
    grep -Eq '/(lvm|lvm2)([[:space:]]|$)' "$tmp/list" || exit 85
fi
mv -f -- "$tmp/image" "$dest"
saved=
echo "Installed verified guest initramfs for $kernel"
