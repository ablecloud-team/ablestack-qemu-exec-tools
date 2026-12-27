#!/bin/ksh
set -eu
cd "$(dirname "$0")"
test "$(id -u)" = 0
test "$(uname -sm)" = 'OpenBSD amd64'
v=$(uname -r)
case "$v" in 8.0|7.9) ;; *) exit 1;; esac
while read -r hash file;do
 test "$(sha256 -q "$file")" = "$hash"
done < SHA256SUMS
export PKG_PATH="$PWD/$v/"
pkg_add qemu-ga py3-psutil py3-yaml
install -d -m 755 /usr/local/libexec/ablestack/process /usr/local/etc
install -m 444 process_*_openbsd.py /usr/local/libexec/ablestack/process/
install -m 555 ablestack_clock /usr/local/libexec/ablestack-clock
install -m 555 ablestack_worker ablestack_init /etc/rc.d/
install -m 444 initialize.py /usr/local/libexec/ablestack/
rcctl disable ntpd
rcctl stop ntpd || true
rcctl enable ablestack_init qemu_ga
/usr/local/bin/python3 -I -B /usr/local/libexec/ablestack/initialize.py --boot-only
rcctl start qemu_ga
if [ "${1:-}" = --golden-image ];then
 test ! -e /home/openbsd
 useradd -m -G wheel -s /bin/ksh openbsd
 echo 'inet autoconf' >/etc/hostname.vio0
 echo 'PasswordAuthentication no' >>/etc/ssh/sshd_config
 echo 'KbdInteractiveAuthentication no' >>/etc/ssh/sshd_config
 echo 'PermitRootLogin no' >>/etc/ssh/sshd_config
 /usr/sbin/sshd -t
 touch /etc/ablestack-firstboot
fi
