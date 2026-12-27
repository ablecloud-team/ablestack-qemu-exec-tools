#!/bin/bash
set -euo pipefail
root=$1
cd "$(dirname "$0")"
for v in 11.1 10.2;do
 mkdir -p "$root/$v"
 while read -r sha file; do
  curl --retry 4 -fsSL "https://cdn.netbsd.org/pub/pkgsrc/packages/NetBSD/amd64/${v%.*}.0/All/$file" -o "$root/$v/$file"
  echo "$sha  $root/$v/$file" | sha256sum -c -
 done <"$v.lock"
done
cp README.md install-netbsd.sh initialize.py ablestack_* ../lib/process/process_{list,action}_netbsd.py "$root/"
echo netbsd >"$root/FAMILY"
(cd "$root";find . -type f ! -name SHA256SUMS -print0|sort -z|xargs -0 sha256sum >SHA256SUMS)
