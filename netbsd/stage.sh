#!/bin/bash
set -euo pipefail
root=$1
cd "$(dirname "$0")"
# A CDN outage must not change the locked package set. Reuse only the
# verified package files, never the old installer or guest adapters.
cache=$(mktemp -d)
trap 'rm -rf "$cache"' EXIT
iso="$cache/ABLESTACK-Tools-netbsd-process-353-9b3656b.iso"
for v in 11.1 10.2;do
 mkdir -p "$root/$v"
 while read -r sha file; do
  if [[ -f "$iso" ]] || ! curl --connect-timeout 10 --max-time 90 --retry 1 -fsSL "https://cdn.netbsd.org/pub/pkgsrc/packages/NetBSD/amd64/${v%.*}.0/All/$file" -o "$root/$v/$file"; then
    if [[ ! -f "$iso" ]]; then
      gh run download 52292165720 -R dhslove/ablestack-qemu-exec-tools -n mold-guest-isos -D "$cache"
      echo "f9798df846d1160b5236ce4fce7ed0bc025b7b77646208d8cef1eeca1c3be609  $iso" | sha256sum -c -
    fi
    isoinfo -R -i "$iso" -x "/$v/$file" >"$root/$v/$file"
  fi
  echo "$sha  $root/$v/$file" | sha256sum -c -
 done <"$v.lock"
done
cp README.md install-netbsd.sh initialize.py ablestack_* ../lib/process/process_{list,action}_netbsd.py "$root/"
echo netbsd >"$root/FAMILY"
(cd "$root";find . -type f ! -name SHA256SUMS -print0|sort -z|xargs -0 sha256sum >SHA256SUMS)
