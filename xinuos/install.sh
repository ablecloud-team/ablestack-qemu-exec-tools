#!/bin/sh
# Copyright 2026 ABLECLOUD. Apache-2.0.
set -eu
PATH=/sbin:/usr/sbin:/bin:/usr/bin:/etc
export PATH
umask 077
cd "$(dirname "$0")"
case "$(uname -s):$(uname -r):$(uname -v):$(uname -m)" in
  UnixWare:5:7.1.4:i386) os=unixware ;;
  SCO_SV:5:6.0.0:i386) os=openserver ;;
  *) echo "Unsupported system" >&2; exit 1 ;;
esac
test "$(cat FAMILY)" = "$os" || { echo "Wrong Tools media" >&2; exit 1; }
case "${1:---check}" in
  --check) exec sh ./inspect.sh ;;
  --install)
    test "$(id -u)" = 0 || exit 1
    dest=/opt/ablestack/xinuos
    mkdir -p "$dest"
    for name in inspect.sh FAMILY; do
        cp "$name" "$dest/$name.new"
        chmod 500 "$dest/$name.new"
        mv -f "$dest/$name.new" "$dest/$name"
    done
    exec "$dest/inspect.sh" ;;
  *) echo 'Use --check or --install' >&2; exit 2 ;;
esac
