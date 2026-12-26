#!/bin/bash
# Copyright 2026 ABLECLOUD. Apache-2.0.
set -euo pipefail
root=$1
cd "$(dirname "$0")"
for v in 15 14;do
 mkdir -p "$root/$v"
 i=0
 while read -r sha name;do
  file=$(printf '%s/%s/%02d.pkg' "$root" "$v" "$i")
  curl --retry 3 -fsSL "https://pkg.freebsd.org/FreeBSD:$v:amd64/latest/$name" -o "$file"
  echo "$sha  $file"|sha256sum -c -
  i=$((i+1))
 done <"$v.lock"
 cp "$v.lock" "$root/"
done
cp README.md install-freebsd.sh ablestack_worker ../lib/process/process_action_freebsd.py ablestack_growufs ablestack-clock ablestack_bootid DataSourceCloudStack.py ../lib/process/process_list_freebsd.py "$root/"
printf 'freebsd\n' >"$root/FAMILY"
(cd "$root" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum >SHA256SUMS)
