#!/usr/bin/env bash
# Copyright 2026 ABLECLOUD. Apache-2.0.
# Offline guest policy setup. Package installation is handled by the ISO entry point.
set -euo pipefail
SOURCE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
fail() {
    printf '{"schemaVersion":1,"profile":"process-management","status":"CHECK_FAILED","featureReady":false,"error":"%s"}\n' "$1"
    exit 4
}
[[ $# == 0 ]] || fail 'No options accepted by the repair payload'
[[ $EUID == 0 ]] || fail 'Root privileges are required'
command -v systemctl >/dev/null || fail 'OFFLINE_PREREQUISITE_MISSING: systemd'
PYTHON=python3
if ! command -v "$PYTHON" >/dev/null || ! "$PYTHON" -c 'import sys; assert sys.version_info >= (3, 8)' 2>/dev/null; then
    PYTHON=python3.9
    if ! command -v "$PYTHON" >/dev/null; then PYTHON=python3.11; fi
    command -v "$PYTHON" >/dev/null || fail 'OFFLINE_PREREQUISITE_MISSING: Python 3.8+'
fi
[[ -r /etc/os-release ]] || fail 'OS identity unavailable'
# Root-owned distribution metadata, not an ISO-supplied script.
# shellcheck source=/dev/null
source /etc/os-release
if [[ ${ID:-} == centos && ${NAME:-} != "CentOS Stream" ]]; then exit 2; fi
case "${ID:-}:${VERSION_ID:-}" in
    rhel:8.*|rhel:9.*|rhel:10.*|sles:15.7|sles:16.0|sles:16.1|fedora:44|fedora:45|centos:9|centos:10|ol:8.*|ol:9.*|ol:10.*|almalinux:8.*|almalinux:9.*|almalinux:10.*|rocky:8*|rocky:9*|rocky:10*|ubuntu:22.04|ubuntu:24.04|ubuntu:26.04|debian:12|debian:13) ;;
    *) fail 'Unsupported Linux repair target' ;;
esac
systemctl is-active --quiet qemu-guest-agent || fail 'QGA must already be installed and running; use distribution offline media first'
if [[ -f "$SOURCE/process_policy.py" ]]; then
    HELPER="$SOURCE/process_policy.py"
else
    HELPER="$SOURCE/../lib/agent_policy/process_policy.py"
fi
[[ -f "$HELPER" ]] || fail 'Policy payload missing'
TARGET=/usr/libexec/ablestack-qemu-exec-tools/agent_policy
# Refuse symlinked administrator destinations instead of replacing their targets.
for directory in /usr/libexec/ablestack-qemu-exec-tools "$TARGET" /usr/libexec/ablestack-qemu-exec-tools/process /var/lib/qemu-ga /var/lib/qemu-ga/ablestack-process-probe; do
    [[ ! -L "$directory" ]] || fail 'Symlinked installation directory'
    [[ ! -e "$directory" || -d "$directory" ]] || fail 'Invalid installation directory'
done
install -d -m 0755 "$TARGET"
[[ ! -L "$TARGET/process_policy.py" ]] || fail 'Symlinked policy helper'
install -m 0755 "$HELPER" "$TARGET/process_policy.py"
install -d -m 0700 /var/lib/qemu-ga/ablestack-process-probe
if command -v getenforce >/dev/null && [[ "$(getenforce)" != Disabled ]]; then
    for tool in semodule semanage restorecon; do
        command -v "$tool" >/dev/null || fail "OFFLINE_PREREQUISITE_MISSING: $tool"
    done
    policy="$SOURCE/ablestack_qga_probe.cil"
    [[ -f "$policy" ]] || fail 'SELinux probe policy missing'
    semodule -i "$policy" || fail 'SELinux probe policy installation failed'
    pattern='/var/lib/qemu-ga/ablestack-process-probe(/.*)?'
    # Existing administrator mapping must agree; never overwrite a conflicting one.
    mapping=$(semanage fcontext -l -C | awk -v p="$pattern" '$1 == p {print $NF}')
    if [[ -z "$mapping" ]]; then
        semanage fcontext -a -t ablestack_qga_probe_t "$pattern" || fail 'SELinux probe mapping failed'
    elif [[ "$mapping" != *:ablestack_qga_probe_t:* ]]; then
        fail 'Conflicting administrator SELinux mapping'
    fi
    restorecon -R /var/lib/qemu-ga/ablestack-process-probe || fail 'SELinux probe labeling failed'
fi
if [[ $ID:$VERSION_ID == sles:15.7 ]]; then
    PYTHON=/usr/bin/python3.11
    "$PYTHON" -I -c 'import signal; assert hasattr(signal, "pidfd_send_signal")' || fail 'SLES 15 SP7 requires python311'
fi
collector="$SOURCE/process_list_linux.py"
[[ -f "$collector" ]] || collector="$SOURCE/../lib/process/process_list_linux.py"
[[ -f "$collector" ]] || fail 'Linux process collector missing'
install -d -m 0755 /usr/libexec/ablestack-qemu-exec-tools/process
[[ ! -L /usr/libexec/ablestack-qemu-exec-tools/process/process_list_linux.py ]] || fail 'Symlinked collector'
[[ ! -L /usr/libexec/ablestack-qemu-exec-tools/process/process-read-launcher ]] || fail 'Symlinked collector launcher'
if command -v getenforce >/dev/null && [[ "$(getenforce)" != Disabled ]]; then
    [[ ! -L "$TARGET/read_policy.py" ]] || fail 'Symlinked collector policy installer'
    install -m 0755 "$SOURCE/read_policy.py" "$TARGET/read_policy.py"
    if ! read_result=$("$PYTHON" "$TARGET/read_policy.py" --apply --payload "$SOURCE"); then
        printf '%s\n' "$read_result"
        exit 4
    fi
else
    install -m 0755 "$SOURCE/process-read-launcher" /usr/libexec/ablestack-qemu-exec-tools/process/process-read-launcher
    install -m 0644 "$collector" /usr/libexec/ablestack-qemu-exec-tools/process/process_list_linux.py
fi
if [[ -f "$SOURCE/install-actions-linux.sh" ]]; then
    PROCESS_PYTHON="$PYTHON" bash "$SOURCE/install-actions-linux.sh"
fi
flag=/usr/libexec/ablestack-qemu-exec-tools/process/use-python311
[[ ! -L $flag ]] || fail 'Symlinked interpreter flag'
if [[ $ID:$VERSION_ID == sles:15.7 ]]; then
    install -o root -g root -m 0644 /dev/null "$flag"
else
    rm -f -- "$flag"
fi
# SLES 16 ships the default RPC filter in /usr/etc. The service reads the
# local override second. Never edit the package file or overwrite a local file.
vendor=/usr/etc/sysconfig/qemu-ga
local_ga=/etc/sysconfig/qemu-ga
if [[ $ID == sles && -f $vendor && ! -e $local_ga ]]; then
    [[ ! -L $local_ga && ! -L $vendor && ! -L /etc/sysconfig ]] || fail 'Unsafe QGA sysconfig path'
    unsafe=$(find "$vendor" /etc/sysconfig -maxdepth 0 \( ! -uid 0 -o -perm /022 \) -print) || fail 'Cannot inspect QGA sysconfig permissions'
    [[ -d /etc/sysconfig && -z $unsafe ]] || fail 'Unsafe QGA sysconfig permissions'
    systemctl cat qemu-guest-agent | grep -E '^EnvironmentFile=-?/etc/sysconfig/qemu-ga$' >/dev/null || fail 'Local QGA override is unsupported'
    (set -C; umask 022; cat "$vendor" >"$local_ga") || fail 'Cannot initialize QGA override'
    if command -v restorecon >/dev/null; then restorecon "$local_ga"; fi
fi
exec "$PYTHON" "$TARGET/process_policy.py" --policy process-management --apply --json
