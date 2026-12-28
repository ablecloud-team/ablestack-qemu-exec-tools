#!/usr/bin/env bash
# Copyright 2026 ABLECLOUD. Apache-2.0.
set -euo pipefail
[ "$(id -u)" = 0 ] || exit 2
here="$(cd "$(dirname "$0")" && pwd -P)"
# shellcheck source=/dev/null
. /etc/os-release
if [[ $ID == centos && ${NAME:-} != "CentOS Stream" ]]; then exit 2; fi
case "$ID:$VERSION_ID:$(uname -m)" in rhel:8.*:x86_64|rhel:9.*:x86_64|rhel:10.*:x86_64|sles:15.7:x86_64|sles:16.0:x86_64|sles:16.1:x86_64|fedora:44:x86_64|fedora:45:x86_64|centos:9:x86_64|centos:10:x86_64|ol:8.*:x86_64|ol:9.*:x86_64|ol:10.*:x86_64|almalinux:8.*:x86_64|almalinux:9.*:x86_64|almalinux:10.*:x86_64|rocky:8.*:x86_64|rocky:9.*:x86_64|rocky:10.*:x86_64|ubuntu:22.04:x86_64|ubuntu:24.04:x86_64|ubuntu:26.04:x86_64|debian:12:x86_64|debian:13:x86_64) ;; *) echo unsupported >&2; exit 2;; esac
python="${PROCESS_PYTHON:-python3}"
if command -v selinuxenabled >/dev/null && selinuxenabled; then
  "$python" "$here/action_policy.py" --apply --payload "$here"
else
  # The same root-owned package transaction is used without SELinux operations.
  "$python" "$here/action_policy_plain.py" "$here"
fi
