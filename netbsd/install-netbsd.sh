#!/bin/sh
set -eu
cd "$(dirname "$0")"
test "$(id -u)" = 0
test "$(uname -sm)" = 'NetBSD amd64'
v=$(uname -r)
case "$v" in 11.1|10.2) ;; *) exit 1;; esac
while read -r hash file;do
 test "$(sha256 -q "$file")" = "$hash"
done < SHA256SUMS
port=$(dmesg | sed -n 's/.*com\([01]\) at .*io 0x2f8-.*/tty0\1/p' | tail -1)
case "$port" in tty00|tty01) ;; *) echo 'COM2 required' >&2; exit 1;; esac
export PKG_PATH="$PWD/$v"
pkg_add "$v"/qemu-guest-agent-*.tgz "$v"/py313-psutil-*.tgz "$v"/py313-yaml-*.tgz
install -d -m 755 /usr/local/libexec/ablestack/process /usr/local/etc
install -m 444 process_*_netbsd.py /usr/local/libexec/ablestack/process/
install -m 555 ablestack_clock /usr/local/libexec/ablestack-clock
install -m 555 ablestack_worker ablestack_init /etc/rc.d/
install -m 444 initialize.py /usr/local/libexec/ablestack/
sed "s,/dev/tty00,/dev/$port," /usr/pkg/share/examples/rc.d/qemu-guest-agent >/etc/rc.d/qemu_guest_agent
chmod 555 /etc/rc.d/qemu_guest_agent
enable() {
 grep -qx "$1" /etc/rc.conf || echo "$1" >>/etc/rc.conf
}
for setting in ntpd=NO ntpdate=NO ablestack_init=YES qemu_guest_agent=YES;do enable "$setting";done
/etc/rc.d/ntpd onestop || :
test -s /var/run/ablestack-boot-id || /usr/pkg/bin/python3.13 -I -B /usr/local/libexec/ablestack/initialize.py --boot-only
/etc/rc.d/qemu_guest_agent restart
if [ "${1:-}" = --golden-image ];then
 id netbsd >/dev/null 2>&1 || useradd -m -G wheel -s /bin/sh netbsd
 usermod -p '*************' root
 usermod -p '*************' netbsd
 for setting in ec2_init=NO inetd=NO postfix=NO sshd=YES dhcpcd=YES;do enable "$setting";done
 if ! grep -qx '# ABLESTACK golden image' /etc/ssh/sshd_config; then
  tmp=$(mktemp /etc/ssh/ablestack.XXXXXX)
  trap 'rm -f "$tmp"' EXIT
  printf '%s\n' '# ABLESTACK golden image' 'PasswordAuthentication no' 'KbdInteractiveAuthentication no' 'PermitRootLogin no' >"$tmp"
  cat /etc/ssh/sshd_config >>"$tmp"
  /usr/sbin/sshd -t -f "$tmp"
  chmod 644 "$tmp"
  mv -f "$tmp" /etc/ssh/sshd_config
  trap - EXIT
 fi
 /usr/sbin/sshd -t
 touch /etc/ablestack-firstboot
fi
