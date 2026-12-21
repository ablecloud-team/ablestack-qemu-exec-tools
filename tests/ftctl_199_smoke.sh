#!/usr/bin/env bash
# Run only on synthetic private images.
set -euo pipefail
export LC_ALL=C
source "$(dirname "$0")/../lib/ftctl/xcolo.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
src_uri=$work/source
dest=$work/target
target=sda
source_format=raw
target_format=qcow2
verify_content=yes
expected_size=8388608
truncate -s "$expected_size" source
printf 'sample' | dd of=source bs=1 seek=512 conv=notrunc status=none
sha256sum source >before
qemu-img() {
  local image=${!#}
  case "$1:$fault" in
    convert:unsupported) return 1 ;;
    compare:read) return 4 ;;
    convert:zero|convert:data|convert:space)
      command qemu-img "$@"
      if [[ $mode == extended ]]; then
        if [[ $fault == data ]]; then
          qemu-io -f qcow2 -c 'write -P 0 512 512' "$image" >/dev/null
        else
          qemu-io -f qcow2 -c 'write -P 1 0 512' "$image" >/dev/null
        fi
      fi ;;
    *) command qemu-img "$@" ;;
  esac
}
df() { if [[ $fault == space ]]; then echo 1; else command df "$@"; fi; }
for spec in unsupported:102 read:100 data:100 space:101 zero:100 zero:0 normal:0; do
  fault=${spec%:*}
  allow_full=1
  [[ $spec != zero:100 ]] || allow_full=0
  mode=extended zero_failure=no mismatch=''
  echo original >target
  rc=0
  ( set -e; ftctl_seed_file ) >result 2>error || rc=$?
  cat result error
  [[ $rc == "${spec#*:}" ]]
  if ((rc)); then
    grep -qx original target
  else
    qemu-img compare -f raw -F qcow2 source target
    [[ $fault != zero ]] || grep -q 'mode=full' result
  fi
  ! compgen -G 'target.ftctl-seed.*' || exit 1
  sha256sum -c before
done
