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
sha256sum -c SHA256SUMS
tmp=$(mktemp -d /var/tmp/abletools.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
tar -xOf "$v/00.pkg" '*/pkg-static' >"$tmp/pkg-static"
chmod 700 "$tmp/pkg-static"
for f in "$v"/*.pkg;do
 "$tmp/pkg-static" add "$f"
done
install -d -o root -g wheel -m 0755 /usr/local/libexec
install -o root -g wheel -m 0555 ablestack-clock /usr/local/libexec/
install -d -m 0755 /usr/local/libexec/ablestack/process
install -m 0555 ablestack_worker /usr/local/etc/rc.d/
install -m 0444 process_action_freebsd.py process_list_freebsd.py /usr/local/libexec/ablestack/process/
install -m 0555 ablestack_bootid /usr/local/etc/rc.d/
service ablestack_bootid start
sysrc qemu_guest_agent_enable=YES
sysrc qemu_guest_agent_flags="-d -p /dev/vtcon/org.qemu.guest_agent.0"
if [ "${1:-}" = --golden-image ];then
 install -o root -g wheel -m 0555 ablestack_growufs /usr/local/etc/rc.d/
 sysrc ablestack_growufs_enable=YES
 sysrc nuageinit_enable=NO firstboot_pkg_upgrade_enable=NO
 sysrc cloudinit_enable=YES cloudinit_dsidentify_enable=NO
 # This mode prepares a new key-only image, never an in-place upgrade.
 sed -i '' '1i\
PermitRootLogin no\
PasswordAuthentication no\
KbdInteractiveAuthentication no
' /etc/ssh/sshd_config
 # A pristine cloud image may not have generated host keys yet.
 /usr/bin/ssh-keygen -A
 /usr/sbin/sshd -t
 sysrc syslogd_flags="-ss"
 # Mold VR offers a host name. Do not accept generic leases without it.
 echo 'require host-name, subnet-mask, dhcp-server-identifier;' >>/etc/dhclient.conf
 cat >/usr/local/etc/rc.d/ablestack_dns <<'RC'
#!/bin/sh
# PROVIDE: ablestack_dns
# REQUIRE: cloudfinal
# KEYWORD: nojail
case "$1" in
faststart|start) if /sbin/resolvconf -l |grep -q '^nameserver ';then /sbin/resolvconf -u;fi;;
esac
RC
 chmod 555 /usr/local/etc/rc.d/ablestack_dns
 site=/usr/local/lib/python3.12/site-packages/ablestack_cloud
 install -d -m 0755 "$site"
 install -m 0644 DataSourceCloudStack.py "$site/"
 touch "$site/__init__.py"
 cat >/usr/local/etc/cloud/cloud.cfg.d/98_ablestack.cfg <<'CFG'
datasource_list: [ConfigDrive, NoCloud, CloudStack, None]
datasource_pkg_list: [ablestack_cloud]
datasource:
  CloudStack:
    max_wait: 35
    timeout: 5
ssh_pwauth: false
disable_root: true
growpart:
  mode: "off"
resize_rootfs: false
CFG
fi
service qemu-guest-agent restart
service qemu-guest-agent status
