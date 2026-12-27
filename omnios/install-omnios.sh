#!/bin/sh
# Copyright 2026 ABLECLOUD. Apache-2.0.
set -eu
PATH=/usr/bin:/usr/sbin
export PATH
umask 022
cd "$(dirname "$0")"
test "$(id -u)" = 0
test "$(zonename)" = global
test "$(isainfo -k)" = amd64
case "$(uname -v):$(grep '^VERSION_ID=' /etc/os-release)" in
 omnios-r151054-*:VERSION_ID=r151054r) v=54;;
 omnios-r151058-*:VERSION_ID=r151058) v=58;;
 omnios-r151060-*:VERSION_ID=r151060) v=60;;
 *) echo "Unsupported OmniOS release" >&2;exit 1;;
esac
test -c /dev/term/b
sha256sum -c SHA256SUMS
svccfg validate agent.xml
svccfg validate worker.xml
root=/usr/local/libexec/ablestack
mkdir -p "$root/process" /usr/local/etc /var/db
if svcs -H application/ablestack-agent >/dev/null 2>&1;then
 svcadm disable -s application/ablestack-agent
fi
cp "$v/qemu-ga" "$root/qemu-ga"
cp ablestack-start "$root/"
cp ablestack-clock "$root/../"
cp process_*_omnios.py "$root/process/"
chmod 555 "$root/qemu-ga" "$root/ablestack-start" "$root/../ablestack-clock" "$root"/process/*.py
"$root/qemu-ga" --version
for svc in agent worker;do
 cp "$svc.xml" "$root/$svc.xml"
 svccfg import "$root/$svc.xml"
done
svcadm enable -s application/ablestack-agent
test "$(svcs -Ho state application/ablestack-agent)" = online
