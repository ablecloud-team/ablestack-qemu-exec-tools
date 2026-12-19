#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export PATH="$tmp/bin:$PATH" MOCK="$tmp"
export FTCTL_FIREWALLD_SERVICE_DIR="$tmp/etc/firewalld/services"
export FTCTL_FIREWALLD_BACKUP_DIR="$tmp/backups"
export FTCTL_FIREWALLD_RUN_DIR="$tmp/run"
export FTCTL_CONFIG_PATH="$root/etc/ablestack-vm-ftctl.conf"
svc=ablestack-vm-ftctl-remote-nbd
tool="$root/bin/ablestack_vm_ftctl_firewalld.sh"
mkdir -p "$tmp/bin" "$FTCTL_FIREWALLD_SERVICE_DIR"
echo existing >"$tmp/etc/firewalld/direct.xml"
cat >"$tmp/bin/systemd-detect-virt" <<'EOF'
#!/bin/sh
test -e "$MOCK/chroot"
EOF
cat >"$tmp/bin/systemctl" <<'EOF'
#!/bin/sh
echo "systemctl $*" >>"$MOCK/log"
test "$1" = is-active
EOF
cat >"$tmp/bin/firewall-offline-cmd" <<'EOF'
#!/bin/bash
set -eu
echo "offline $*" >>"$MOCK/log"
case "$*" in
  --get-default-zone) echo public ;;
  --check-config) ;;
  *--get-ports*) sed -n 's/.* port="\([0-9-]*\)".*/\1\/tcp/p' "$FTCTL_FIREWALLD_SERVICE_DIR"/*.xml ;;
  *--add-service=*) touch "$MOCK/registered" ;;
  *--query-service=*) test -e "$MOCK/registered" ;;
  *) exit 3 ;;
esac
EOF
cat >"$tmp/bin/firewall-cmd" <<'EOF'
#!/bin/bash
echo "live $*" >>"$MOCK/log"
case "$*" in
  --state) echo running ;;
  --get-default-zone) echo public ;;
  *--get-services*) echo ablestack-vm-ftctl-remote-nbd ;;
  *--get-ports*) firewall-offline-cmd "$@" ;;
  *--info-service*) echo "  ports: $(firewall-offline-cmd --get-ports|xargs)" ;;
  *--add-service=*) touch "$MOCK/add" ;;
  *--query-service=*) test ! -e "$MOCK/fail-query" ;;
  *--reload*|*--runtime-to-permanent*|*--complete-reload*) exit 9 ;;
esac
EOF
for toolname in nft ipset ebtables-save ip6tables-save; do
  printf '%s\n' '#!/bin/sh' 'exit 0' >"$tmp/bin/$toolname"
done
cat >"$tmp/bin/iptables-save" <<'EOF'
#!/bin/sh
test ! -e "$MOCK/fail-save" || exit 17
echo '*filter'
echo ':FORWARD ACCEPT [0:0]'
echo ':SECURITYGROUP - [0:0]'
echo '-A FORWARD -j SECURITYGROUP'
if test -e "$MOCK/lost-rule" && test -e "$MOCK/add"; then exit 0; fi
echo '-A SECURITYGROUP -p tcp --dport 443 -j ACCEPT'
echo '-A SECURITYGROUP -j DROP'
EOF
chmod +x "$tmp/bin/"*
touch "$tmp/chroot"
bash "$tool" apply
grep -q 'port="10809-10872"' "$FTCTL_FIREWALLD_SERVICE_DIR/$svc.xml"
grep -q "offline --zone=public --add-service=$svc" "$tmp/log"
! grep -Eq '^(live|systemctl)' "$tmp/log" || exit 1
cmp "$tmp/etc/firewalld/direct.xml" "$tmp"/backups/*/firewalld/direct.xml
rm "$tmp/chroot"
touch "$tmp/fail-save"
if bash "$tool" apply; then exit 1; fi
test ! -e "$tmp/add"
rm "$tmp/fail-save"
touch "$tmp/lost-rule"
if bash "$tool" reload 2>"$tmp/error"; then exit 1; fi
grep -q 'existing chain changed' "$tmp/error"
grep -q 'SECURITYGROUP -j DROP' "$tmp"/backups/*/iptables-save
rm "$tmp/lost-rule"
touch "$tmp/fail-query"
if bash "$tool" apply; then exit 1; fi
rm "$tmp/fail-query"
bash "$tool" reload
if grep -Eq -- '--(complete-)?reload|--runtime-to-permanent|systemctl (reload|restart)' "$tmp/log"; then exit 1; fi
echo "FTCTL offline, backup and external-chain regression PASS"
