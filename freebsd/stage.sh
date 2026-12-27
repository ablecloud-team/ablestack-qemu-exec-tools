#!/bin/bash
# Copyright 2026 ABLECLOUD. Apache-2.0.
set -euo pipefail
root=$1
cd "$(dirname "$0")"
cache=$(mktemp -d)
trap 'rm -rf "$cache"' EXIT

# The rolling FreeBSD mirror may prune a locked package. Only reuse a
# release member whose bytes match this source tree's package lock.
released_package() {
 local member=$1 file=$2
 if [[ ! -s "$cache/media.iso" ]]; then
  local url
  # Avoid shared anonymous API quotas on hosted runners. Never send auth
  # to the asset redirect. Each recovered package must match the lock.
  local -a auth=()
  if [[ -n "${GH_TOKEN:-}" ]]; then
   auth=(-H "Authorization: Bearer $GH_TOKEN")
  fi
  if ! url=$(curl "${auth[@]}" --retry 3 --max-time 45 -fsS https://api.github.com/repos/ablecloud-team/ablestack-qemu-exec-tools/releases/tags/v0.11.1 |
   python3 -c 'import json,sys,re
urls = [a["browser_download_url"] for a in json.load(sys.stdin)["assets"]
        if re.fullmatch(r"ABLESTACK-Tools-freebsd-process-[0-9]+-[a-f0-9]+\.iso",a["name"])]
url, = urls
print(url)'); then
   url='https://github.com/ablecloud-team/ablestack-qemu-exec-tools/releases/download/v0.11.1/ABLESTACK-Tools-freebsd-process-342-5dce9b5.iso'
  fi
  curl --retry 3 -fsSL "$url" -o "$cache/media.iso"
 fi
 isoinfo -R -i "$cache/media.iso" -x "/$member" >"$file"
}

for v in 15 14;do
 mkdir -p "$root/$v"
 i=0
 while read -r sha name;do
  member=$(printf '%s/%02d.pkg' "$v" "$i")
  file="$root/$member"
  if [[ -s "$cache/media.iso" ]] || ! curl --retry 3 -fsSL "https://pkg.freebsd.org/FreeBSD:$v:amd64/latest/$name" -o "$file";then
   released_package "$member" "$file"
  fi
  echo "$sha  $file"|sha256sum -c -
  i=$((i+1))
 done <"$v.lock"
 cp "$v.lock" "$root/"
done
cp README.md install-freebsd.sh ablestack_worker ../lib/process/process_action_freebsd.py ablestack_growufs ablestack-clock ablestack_bootid DataSourceCloudStack.py ../lib/process/process_list_freebsd.py "$root/"
printf 'freebsd\n' >"$root/FAMILY"
(cd "$root" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum >SHA256SUMS)
