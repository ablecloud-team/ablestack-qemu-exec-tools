#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
mkdir -p "${TMP}/bin" "${TMP}/firewalld/services"

cat > "${TMP}/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
[[ "${1-}" == "is-active" ]]
EOF

cat > "${TMP}/bin/firewall-cmd" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FTCTL_FIREWALLD_TEST_LOG}"
case "$*" in
  *--state*) printf 'running\n' ;;
  *--info-service=*) echo "  ports: $EXPECTED" ;;
  *--get-ports*) echo "$EXPECTED" ;;
  *--get-default-zone*) printf 'public\n' ;;
  *--get-active-zones*) printf 'public\n  interfaces: bridge0\n' ;;
  *--get-services*) printf 'ssh dhcpv6-client ablestack-vm-ftctl-remote-nbd\n' ;;
esac
EOF
cat > "$TMP/bin/systemd-detect-virt" <<'EOF'
#!/bin/sh
exit 1
EOF
for tool in iptables-save ip6tables-save ebtables-save ipset nft; do
  printf '%s\n' '#!/bin/sh' 'exit 0' > "$TMP/bin/$tool"
done
chmod +x "$TMP/bin/"* # isolate this test from the runner kernel

echo "<service/>" > "${TMP}/firewalld/services/ablestack-vm-ftctl-remote-nbd.xml"
export FTCTL_FIREWALLD_BACKUP_DIR="$TMP/backup"
export EXPECTED="9000/tcp 9998/tcp 9003/tcp 9004/tcp 10809-10872/tcp 9100-9259/tcp 9198-9213/tcp 11809-11824/tcp"
FTCTL_FIREWALLD_TEST_LOG="${TMP}/firewall.log" \
FTCTL_FIREWALLD_SERVICE_DIR="${TMP}/firewalld/services" \
FTCTL_CONFIG_PATH="${ROOT}/etc/ablestack-vm-ftctl.conf" \
PATH="${TMP}/bin:${PATH}" \
  bash "${ROOT}/bin/ablestack_vm_ftctl_firewalld.sh" apply >/dev/null

test -s "${TMP}/firewalld/services/ablestack-vm-ftctl-remote-nbd.xml"
if grep -q -- '--reload' "${TMP}/firewall.log"; then
  echo '[ERR] firewalld reload is forbidden during package apply' >&2
  exit 1
fi
grep -q -- '--permanent --zone=public --add-service=ablestack-vm-ftctl-remote-nbd' "${TMP}/firewall.log"
grep -q -- '--zone=public --add-service=ablestack-vm-ftctl-remote-nbd' "${TMP}/firewall.log"
if grep -q -- ' --add-port=' "${TMP}/firewall.log"; then
  echo '[ERR] explicit runtime ports were added despite a known service' >&2
  exit 1
fi

echo 'ftctl firewalld no-reload smoke: PASS'
