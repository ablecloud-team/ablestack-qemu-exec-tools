#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
export V2K_LIB_DIR="$ROOT/lib/v2k"
source lib/v2k/engine.sh
source lib/ftctl/guestprep.sh
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
lsblk() { printf '%s\n' "$tree"; }
tree=$'/dev/mapper/rl-root lvm\n/dev/rbd4p2 part\n/dev/rbd4 disk'
if v2k_linux_bootstrap_owned_device /dev/rl/root /dev/nbd8; then exit 1; fi
tree=$'/dev/mapper/rl-root lvm\n/dev/nbd8p3 part\n/dev/nbd8 disk'
v2k_linux_bootstrap_owned_device /dev/rl/root /dev/nbd8
tree+=$'\n/dev/nbd80 disk'
if v2k_linux_bootstrap_owned_device /dev/rl/root /dev/nbd8; then exit 1; fi
tree=''
if v2k_linux_bootstrap_owned_device /dev/rl/root /dev/nbd8; then exit 1; fi
export TRACK="$tmp"
cat > "$tmp/qemu-nbd" <<'PY'
#!/usr/bin/env python3
import sys, os, socket, signal
assert not any(a.startswith("--connect") for a in sys.argv)
assert "--format=raw" in sys.argv
assert sys.argv[-1] == "rbd:pool/demo-ftctl-test-job"
name = next(a.split("=", 1)[1] for a in sys.argv if a.startswith("--socket="))
with open(os.environ['TRACK'] + '/args', 'w') as f:
    f.write(' '.join(sys.argv))
s=socket.socket(socket.AF_UNIX)
s.bind(name)
signal.pause()
PY
cat > "$tmp/virt-customize" <<'SH'
#!/bin/bash
set -eu
[[ "$LIBGUESTFS_BACKEND" == direct && "$*" == *--no-network* ]]
while [[ "$1" != -a ]]; do shift; done
[[ "$2" == nbd://?socket=* && -S "${2#*socket=}" ]]
echo "${2#*socket=}" > "$TRACK/socket"
exit "${MOCK_RC:-0}"
SH
for bin in mount rbd lvm vgchange chroot; do
    printf '#!/bin/bash\ntouch "$TRACK/unsafe"\nexit 1\n' > "$tmp/$bin"
done
chmod +x "$tmp"/*
export PATH="$tmp:$PATH"
cat > "$tmp/manifest" <<'JSON'
{"runUuid":"job","target":{"format":"raw"},"disks":[{"transfer":{"target_path":"rbd:pool/demo-ftctl-test-job"}}]}
JSON
ftctl_guestprep_linux "$tmp/manifest" "$tmp/run" test
[[ ! -e "$(cat "$tmp/socket")" ]]
export MOCK_RC=80
rc=0
ftctl_guestprep_linux "$tmp/manifest" "$tmp/run" test || rc=$?
[[ "$rc" == 80 && ! -e "$(cat "$tmp/socket")" ]]
sed -i 's/ftctl-test-job/ftctl-test-another/' "$tmp/manifest"
rc=0
ftctl_guestprep_linux "$tmp/manifest" "$tmp/run" test || rc=$?
[[ "$rc" == 63 && ! -e "$tmp/unsafe" ]]
echo 'DR guest disk isolation PASS'
