#!/bin/sh
# Copyright 2026 ABLECLOUD. Apache-2.0.
# Non-mutating data collection. Exclude serial numbers and command lines.
PATH=/sbin:/usr/sbin:/bin:/usr/bin:/etc
export PATH
LC_ALL=C
export LC_ALL
uname -srm
df -k /
sdiconfig -l
ifconfig net0
for f in /usr/lib/fs/vxfs/fsadm /etc/fs/vxfs/fsadm /usr/bin/python3 /usr/bin/perl /usr/local/bin/python3 /opt/xinuos/bin/python3; do
    if test -x "$f"; then echo "Available: $f"; fi
done
for d in /dev/rdsk/c0b0t0d0s0 /dev/rdsk/c0b0t0d0s7 /dev/rdsk/0s0; do
    if test -c "$d" && prtvtoc "$d"; then exit 0; fi
done
echo 'Unable to determine root disk layout' >&2
exit 1
