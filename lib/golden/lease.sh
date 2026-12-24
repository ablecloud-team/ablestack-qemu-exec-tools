#!/bin/bash
# Cloud-init 24.4 expects the DHCP server in networkd leases even with NM.
set -eu
export LC_ALL=C
path=/run/systemd/netif/leases/ablestack-cloudstack
rm -f "$path"
iface=$(ip -4 route show default | awk 'NR==1 {print $5}')
[[ -n "$iface" ]] || exit 0
vr=$(nmcli -t -f DHCP4.OPTION dev show "$iface" | awk -F ' = ' '/dhcp_server_identifier = /{print $2;exit}')
[[ "$vr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || exit 0
curl --noproxy '*' -fsS --connect-timeout 2 --max-time 4 -o /dev/null "http://$vr/latest/meta-data/instance-id" || exit 0
mkdir -p /run/systemd/netif/leases
printf 'SERVER_ADDRESS=%s\n' "$vr" > "$path"
