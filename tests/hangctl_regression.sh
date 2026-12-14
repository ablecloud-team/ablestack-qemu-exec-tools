#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Shell-only release check. No live libvirt connection or cluster credentials.
set -euo pipefail
cd "$(dirname "$0")/.."
suites=(tests/hangctl_*_smoke.sh)
for script in bin/ablestack_vm_hangctl.sh lib/hangctl/*.sh "${suites[@]}"; do
  bash -n "$script"
done
pass=0
fail=0
for script in "${suites[@]}"; do
  printf 'Running %s\n' "$script"
  if timeout -k 5 180 bash "$script"; then
    pass=$((pass+1))
  else
    printf 'FAIL %s\n' "$script" >&2
    fail=$((fail+1))
  fi
done
printf 'hangctl: %d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
