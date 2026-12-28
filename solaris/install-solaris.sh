#!/usr/bin/bash
[ -n "${BASH_VERSION:-}" ] || exec /usr/bin/bash "$0" "$@"
set -eu
PATH=/usr/bin:/usr/sbin
export PATH
umask 022
cd "$(dirname "$0")"
test "$EUID" = 0
test "$(ps -p $$ -o zone= | tr -d ' ')" = global
test "$(isainfo -k)" = amd64
case "$(uname -s) $(uname -r) $(uname -v)" in
 "SunOS 5.10 "*) test -x /usr/bin/python3 ;;
 "SunOS 5.11 11.4.90.212.0") ;;
 *) echo "Unsupported Solaris release" >&2; exit 1 ;;
esac
test -c /dev/term/b
/usr/bin/python3 -I - <<'PY'
import hashlib,pathlib,sys,struct,termios,zlib
if sys.version_info < (3, 9) or struct.calcsize('P') != 8:
    raise SystemExit('64-bit Python 3.9 or later required')
for record in pathlib.Path('SHA256SUMS').read_text().splitlines():
    digest, path = record.split(None, 1)
    if hashlib.sha256(pathlib.Path(path).read_bytes()).hexdigest() != digest:
        raise SystemExit('Checksum mismatch: '+path)
PY
svccfg validate agent.xml
svccfg validate worker.xml
svccfg validate init.xml
root=/usr/local/libexec/ablestack
mkdir -p "$root/process" /usr/local/etc /var/db
for svc in worker agent;do
 if svcs -H application/ablestack-$svc >/dev/null 2>&1;then
  svcadm disable -st application/ablestack-$svc
 fi
done
cp ablestack-grow10.py ablestack-start ablestack-init.py ablestack-agent.py "$root/"
cp ablestack-clock "$root/../"
cp process_*_solaris.py "$root/process/"
chmod 555 "$root/ablestack-agent.py" "$root/ablestack-start" "$root/../ablestack-clock" "$root"/process/*.py
for svc in agent worker init;do
 cp "$svc.xml" "$root/$svc.xml"
 svccfg import "$root/$svc.xml"
done
svcadm enable -s application/ablestack-agent
test "$(svcs -Ho state application/ablestack-agent)" = online
