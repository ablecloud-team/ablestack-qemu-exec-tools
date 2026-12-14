#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
source "$root/lib/hangctl/timeline.sh"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
HANGCTL_STATE_DIR=$tmp
HANGCTL_SAMPLE_MAX_AGE_SEC=90
identity=01234567-89ab-cdef-0123-456789abcdef:123:456
fixture_boot=12345678-abcd-1234-abcd-123456789abc
hangctl_boot_id() { echo "$fixture_boot"; }
date() { echo 'wall clock unexpectedly read' >&2; exit 1; }
observe() {
  hangctl_timeline_read vm "$identity" "$1" rev
  hangctl_timeline_advance "$1" "$2" "$3" "${4:-120}"
  hangctl_timeline_write vm "$identity" "$1" rev SUSPECT
}
observe 100 0 ACTIVE
observe 170 1 STOPPED
observe 229 1 STOPPED
[[ $HANGCTL_QMP_AGE == 59 && $HANGCTL_STOPPED_AGE == 59 && $HANGCTL_FAILURES == 2 ]]
observe 289 1 STOPPED
[[ $HANGCTL_STOPPED_AGE == 119 && $HANGCTL_CONFIRMATIONS == 0 ]]
observe 290 1 STOPPED
observe 290 1 STOPPED
[[ $HANGCTL_STOPPED_AGE == 120 && $HANGCTL_CONFIRMATIONS == 1 ]]
observe 300 1 ACTIVE
[[ $HANGCTL_QMP_AGE == 130 && $HANGCTL_STOPPED_AGE == 0 && $HANGCTL_CONFIRMATIONS == 0 ]]
observe 310 1 STOPPED 300
for t in 370 430 490 550 609; do observe "$t" 1 STOPPED 300; done
[[ $HANGCTL_STOPPED_AGE == 299 && $HANGCTL_CONFIRMATIONS == 0 ]]
observe 610 1 STOPPED 300
[[ $HANGCTL_STOPPED_AGE == 300 && $HANGCTL_CONFIRMATIONS == 1 ]]
observe 720 1 STOPPED
[[ $HANGCTL_FAILURES == 1 && $HANGCTL_STOPPED_AGE == 0 ]]
observe 700 1 STOPPED
[[ $HANGCTL_FAILURES == 1 && $HANGCTL_QMP_AGE == 0 ]]
identity=01234567-89ab-cdef-0123-456789abcdef:123:789
observe 730 1 STOPPED
[[ $HANGCTL_FAILURES == 1 ]]
fixture_boot=87654321-abcd-1234-abcd-123456789abc
observe 740 1 STOPPED
[[ $HANGCTL_FAILURES == 1 ]]
echo last_change_ts=1 > "$tmp/vm.liveness"
observe 750 1 STOPPED
[[ $HANGCTL_FAILURES == 1 ]]
observe 755 0 ACTIVE
[[ $HANGCTL_FAILURES == 0 && $HANGCTL_QMP_AGE == 0 && $HANGCTL_LAST_ACTIVITY == 755 ]]
echo 'PASS same-generation monotonic windows, consecutive samples, gaps and recovery'
