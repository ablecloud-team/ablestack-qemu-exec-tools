#!/usr/bin/env bash
# Optional integration test on an isolated Rocky Linux host with firewalld,
# iptables, dbus-daemon and mount/network namespace support.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ${1:-} != --private ]]; then
  FTCTL_OUTER_NET=$(readlink /proc/self/ns/net)
  FTCTL_OUTER_MNT=$(readlink /proc/self/ns/mnt)
  export FTCTL_OUTER_NET FTCTL_OUTER_MNT
  exec unshare -mnfp --mount-proc bash tests/ftctl_firewalld_netns_smoke.sh --private
fi
[[ $(readlink /proc/self/ns/net) != "${FTCTL_OUTER_NET:?}" ]]
[[ $(readlink /proc/self/ns/mnt) != "${FTCTL_OUTER_MNT:?}" ]]
mount --make-rprivate /
mount -t tmpfs tmpfs /run
mount -t tmpfs tmpfs /var/log
mount -t tmpfs tmpfs /etc/firewalld
mkdir -p /run/{dbus,svc} /etc/firewalld/{services,zones}
export FTCTL_FIREWALLD_BACKUP_DIR=/run/svc/backups
export FTCTL_FIREWALLD_RUN_DIR=/run/svc/rules
export FTCTL_CONFIG_PATH=/run/svc/ftctl.conf
cp etc/ablestack-vm-ftctl.conf "$FTCTL_CONFIG_PATH"
export DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket
export PATH=/run/svc:$PATH
unset XDG_RUNTIME_DIR
printf '%s\n' '#!/bin/bash' '[[ $1 == is-active && -e /run/svc/online ]]' >/run/svc/systemctl
chmod +x /run/svc/systemctl
printf '%s\n' 'FirewallBackend=iptables' 'DefaultZone=public' >/etc/firewalld/firewalld.conf
fw=bin/ablestack_vm_ftctl_firewalld.sh
bash "$fw" apply
firewall-offline-cmd --zone=public --query-service=ablestack-vm-ftctl-remote-nbd
dbus-daemon --session --address="$DBUS_SYSTEM_BUS_ADDRESS" --fork --nopidfile
ip link set lo up
firewalld --nofork --nopid --log-target=console >/run/fw.log 2>&1 &
daemon=$!
trap 'kill "$daemon" 2>/dev/null || true' EXIT
for _ in {1..20}; do
  if firewall-cmd --state 2>/dev/null |grep -qx running; then break; fi
  sleep .4
done
firewall-cmd --state || { cat /run/fw.log; exit 1; }
touch /run/svc/online
iptables -N TEST-SG
iptables -I INPUT 1 -i lo -p tcp --dport 38081:38082 -j TEST-SG
iptables -A TEST-SG -p tcp --dport 38082 -j REJECT --reject-with tcp-reset
iptables -A TEST-SG -p tcp --dport 38081 -j ACCEPT
iptables -N libvirt-in
iptables -I FORWARD 1 -j libvirt-in
iptables -A libvirt-in -j RETURN
firewall-cmd --zone=public --add-port=38085/tcp
firewall-cmd --direct --add-rule ipv4 filter INPUT 0 -s 192.0.2.11 -p tcp --dport 38084 -j ACCEPT
check_sg() {
  python3 - <<'PY'
import socket
for port, allowed in [(38081, True), (38082, False)]:
    with socket.socket() as server, socket.socket() as client:
        server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        server.bind(("127.0.0.1", port))
        server.listen()
        client.settimeout(1)
        ok = client.connect_ex(server.getsockname()) == 0
        assert ok == allowed, (port, ok)
        if ok:
            with server.accept()[0] as conn:
                conn.sendall(b"OK")
                assert client.recv(2) == b"OK"
        print("SG",port,"accepted" if ok else "rejected")
PY
  iptables -C FORWARD -j libvirt-in
  firewall-cmd --zone=public --query-port=38085/tcp
  firewall-cmd --direct --query-rule ipv4 filter INPUT 0 -s 192.0.2.11 -p tcp --dport 38084 -j ACCEPT
}
check_sg
bash "$fw" apply
check_sg
sed -i 's/FTCTL_REMOTE_NBD_PORT_COUNT="64"/FTCTL_REMOTE_NBD_PORT_COUNT="65"/' "$FTCTL_CONFIG_PATH"
bash "$fw" reload
check_sg
bash "$fw" status
iptables -S IN_public_allow |grep '10809:10873'
grep -q -- '-A TEST-SG .*38082' "$FTCTL_FIREWALLD_BACKUP_DIR"/*/iptables-save
echo 'SG live regression PASS'
