#!/bin/bash
set -euo pipefail
root=$1
cd "$(dirname "$0")"
for v in 8.0 7.9;do
 mkdir -p "$root/$v"
 while read -r sha file; do
  curl --retry 4 -fsSL "https://cdn.openbsd.org/pub/OpenBSD/$v/packages/amd64/$file" -o "$root/$v/$file"
  echo "$sha  $root/$v/$file" | sha256sum -c -
 done <"$v.lock"
done
cp README.md install-openbsd.sh initialize.py ablestack_* ../lib/process/process_{list,action}_openbsd.py "$root/"
echo openbsd >"$root/FAMILY"
(cd "$root";find . -type f ! -name SHA256SUMS -print0|sort -z|xargs -0 sha256sum >SHA256SUMS)
