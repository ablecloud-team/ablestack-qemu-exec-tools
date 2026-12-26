#!/bin/sh
# Copyright 2026 ABLECLOUD. Apache-2.0.
set -eu
PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin
export PATH
test "$(id -u)" = 0
test "$(uname -sm)" = "FreeBSD amd64"
case "$(freebsd-version -u)" in
15.2-RELEASE*) v=15;;
14.5-RELEASE*) v=14;;
*) echo "Requires FreeBSD 15.2 or 14.5 amd64" >&2; exit 1;;
esac
cd "$(dirname "$0")"
sha256 -c SHA256SUMS
tmp=$(mktemp -d /var/tmp/abletools.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
tar -xOf "$v/00.pkg" '*/pkg-static' >"$tmp/pkg-static"
chmod 700 "$tmp/pkg-static"
for f in "$v"/*.pkg;do
 "$tmp/pkg-static" add -y "$f"
done
sysrc qemu_guest_agent_enable=YES
sysrc qemu_guest_agent_flags="-d -p /dev/vtcon/org.qemu.guest_agent.0"
if [ "${1:-}" = --golden-image ];then
 install -o root -g wheel -m 0555 ablestack_growufs /usr/local/etc/rc.d/
 sysrc ablestack_growufs_enable=YES
fi
service qemu-guest-agent restart
service qemu-guest-agent status
