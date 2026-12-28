#!/bin/bash
# Copyright 2026 ABLECLOUD. Apache-2.0.
set -euo pipefail
case $1 in unixware|openserver) ;; *) exit 2;; esac
mkdir -p "$2"
cp "$(dirname "$0")/install.sh" "$2/install-$1.sh"
cp "$(dirname "$0")"/{inspect.sh,configure,seed.pl,process.pl,README.md} "$2/"
cp "$(dirname "$0")/$1"/README.{create,usage} "$2/"
echo "$1" > "$2/FAMILY"
(cd "$2" && sha256sum FAMILY README.md README.create README.usage configure *.pl *.sh >SHA256SUMS)
