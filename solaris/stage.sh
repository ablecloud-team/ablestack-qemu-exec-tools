#!/bin/bash
set -euo pipefail
root=$1
cd "$(dirname "$0")"
mkdir -p "$root"
cp README.md install-solaris.sh ablestack-* *.xml ../lib/process/process_{list,action}_solaris.py "$root/"
echo solaris >"$root/FAMILY"
(cd "$root";find . -type f ! -name SHA256SUMS -print0|sort -z|xargs -0 sha256sum >SHA256SUMS)
