#!/bin/bash
# Copyright 2026 ABLECLOUD. Apache-2.0.
set -euo pipefail
src=$(realpath "$(dirname "$0")")
dest=$(realpath "$1")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
# Resolve only the three public SVR5 libc symbols at runtime.
echo 'void _exit(void){} void settimeofday(void){} void gettimeofday(void){}' >abi.c
gcc -m32 -nostdlib -fno-stack-protector -shared -Wl,-soname,libc.so.1 -o abi.so abi.c
gcc -m32 -march=i386 -nostdlib -fno-stack-protector -fno-pie -no-pie -Wl,-dynamic-linker,/usr/lib/libc.so.1,--hash-style=sysv,-z,norelro,--build-id=none -o "$dest/clock" "$src/clock.c" ./abi.so
readelf -d "$dest/clock" | grep 'libc.so.1'
for pkg in I/IS/ISHIGAKI/JSON-PP-4.16.tar.gz M/MS/MSHELOR/Digest-SHA-PurePerl-6.04.tar.gz; do
    curl -fsSL --retry 3 "https://cpan.metacpan.org/authors/id/$pkg" -O
done
sha256sum -c <<'HASH'
8bc2f162bafc42645c489905ad72540f0d3c284b360c96299095183c30cc9789  JSON-PP-4.16.tar.gz
e713bc85f6bddce6aa01a8e7a51dd1f0ae0eb84d2c186bb8ee82f275a7773512  Digest-SHA-PurePerl-6.04.tar.gz
HASH
for a in *.tar.gz;do tar xzf "$a";done
cp -r JSON-PP-*/lib/JSON Digest-SHA-*/lib/Digest "$dest/"
cp *.tar.gz "$dest/"
perl -I"$dest" -c "$dest/agent.pl"
