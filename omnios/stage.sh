#!/bin/bash
set -euo pipefail
root=$1
cd "$(dirname "$0")"
for v in 54 58 60;do
 mkdir -p "$root/$v"
 while read -r sha file url;do
  curl --retry 5 --max-time 180 -fsSL "$url" | gzip -dc >"$root/$v/$file"
  echo "$sha  $root/$v/$file" | sha256sum -c -
 done <"$v.lock"
done
cp README.md install-omnios.sh ablestack-* *.xml ../lib/process/process_{list,action}_omnios.py "$root/"
echo omnios >"$root/FAMILY"
(cd "$root";find . -type f ! -name SHA256SUMS -print0|sort -z|xargs -0 sha256sum >SHA256SUMS)
