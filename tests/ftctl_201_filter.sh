#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/../lib/ftctl/xcolo.sh"
ftctl_xcolo_qmp() {
  [[ $3 == *qom-get* ]]
  ((++reads))
  printf -v "$4" '%s' "$response"
  printf -v "$5" '%s' "$((reads <= unavailable))"
}
reads=0 unavailable=1 response='{"return":"compare0-0"}'
ftctl_xcolo_filter_read local vm /objects/comp0 primary_in value
[[ $value == compare0-0 && $reads == 2 ]]
reads=0 unavailable=0 response='{"return":"wrong"}'
ftctl_xcolo_filter_read local vm /objects/comp0 primary_in value
[[ $value == wrong && $reads == 1 ]]
reads=0 unavailable=3
if ftctl_xcolo_filter_read local vm /objects/comp0 primary_in value; then exit 1; fi
[[ $value == unknown && $reads == 3 ]]
echo 'filter query retry OK'
