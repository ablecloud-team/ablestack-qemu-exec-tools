#!/usr/bin/env bash
# Run only on synthetic private images.
set -euo pipefail
export LC_ALL=C
source "$(dirname "$0")/../lib/ftctl/xcolo.sh"
export PYTHONPATH="$(cd "$(dirname "$0")/../lib/ftctl" && pwd)"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
sample_key=fixture
python3() { if [[ $1 == */xcolo_verify.py ]]; then [[ $fault != read ]] || return 4; shift; command python3 -c 'import sys,xcolo_verify as v; a,b,f,n,k=sys.argv[1:];sys.exit(v.compare(a,b,f,int(n),k,"raw"))' "$@"; else command python3 "$@"; fi; }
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
for spec in unsupported:102 read:100 data:100 zero:100 normal:0; do
  fault=${spec%:*}
  mode=extended zero_failure=no mismatch=''
  echo original >target
  rc=0
  ( set -e; ftctl_seed_file ) >result 2>error || rc=$?
  cat result error
  [[ $rc == "${spec#*:}" ]]
  if ((rc)); then
    grep -qx original target
  fi
  ! compgen -G 'target.ftctl-seed.*' || exit 1
  sha256sum -c before
done

# A verified mismatch on a live GFS2 copy gets one full rewrite. A
# persistent mismatch and unreadable images must leave the target intact.
stat() {
  if [[ "$1" == -f && "$3" == %t ]]; then echo 1161970; else command stat "$@"; fi
}
live_seed=yes
mode=default
fault=normal
qemu-img() {
  local image=${!#}
  command qemu-img "$@" || return $?
  if [[ $1 == convert ]]; then
    echo "$*" >> attempts
    if [[ "$*" != *"-S 0"* || "$fault" == persistent ]]; then
      qemu-io -f qcow2 -c 'write -P 0 512 512' "$image" >/dev/null
    fi
  fi
}
for fault in normal persistent read cold; do
  if [[ "$fault" == cold ]]; then live_seed=no; cold_gfs2=yes; fi
  : >attempts
  echo original >target
  rc=0
  ( set -e; ftctl_seed_file ) >result 2>error || rc=$?
  case "$fault" in
    normal|cold) [[ $rc == 0 ]]; command qemu-img compare -f raw -F qcow2 source target ;;
    *) [[ $rc == 100 ]]; grep -qx original target ;;
  esac
  if [[ $fault == read ]]; then
    [[ $(wc -l <attempts) == 1 ]]
  else
    [[ $(wc -l <attempts) == 2 ]]
    grep -q -- '-S 0' attempts
  fi
  ! compgen -G 'target.ftctl-seed.*' || exit 1
done
