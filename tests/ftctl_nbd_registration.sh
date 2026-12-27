#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
cd "$(dirname "$0")/.."
source lib/ftctl/xcolo.sh
FTCTL_PROFILE_PRIMARY_URI=p
FTCTL_PROFILE_SECONDARY_URI=s
FTCTL_XCOLO_QMP_TIMEOUT_SEC=3
work=$(mktemp -d)
trap 'rm -f "$work"/{adds,queries,events}; rmdir "$work"' EXIT
sleep() { :; }
ftctl_state_get() {
  if [[ $scenario == fenced && -s $work/adds ]]; then echo required; else echo clear; fi
}
ftctl_log_event() { echo "$2 $3 ${6:-}" >> "$work/events"; }
ftctl_xcolo_sample_identity() {
  if [[ $scenario == restart && -s $work/adds && $2 == s ]]; then echo changed; else echo "$2"; fi
}
ftctl_xcolo_query_status_name() { printf -v "$3" %s inmigrate; }
ftctl_xcolo_qmp() {
  local payload=$3 result="" n q
  [[ $1 == s && $2 == peer && $FTCTL_XCOLO_QMP_TIMEOUT_SEC == "$wanted" ]] || exit 2
  n=$(wc -l < "$work/adds")
  printf -v "$5" %s 0
  case "$payload" in
    *nbd-server-add*)
      jq -e '.arguments=={"device":"base-b","writable":true}' <<<"$payload" >/dev/null || exit 3
      echo add >> "$work/adds"
      case $scenario in
        ok) result='{"return":{}}' ;;
        denied) result='{"error":{"desc":"not writable"}}' ;;
        missing) [[ $n == 0 ]] && printf -v "$5" %s 143 || result='{"return":{}}' ;;
        empty) result='' ;;
        *) printf -v "$5" %s 143 ;;
      esac ;;
    *query-block-exports*)
      echo query >> "$work/queries"
      q=$(wc -l < "$work/queries")
      local prev='{"id":"base-a","node-name":"base-a","type":"nbd","shutting-down":false}'
      local item='{"id":"base-b","node-name":"base-b","type":"nbd","shutting-down":false}'
      result="{\"return\":[$prev,$item]}"
      if [[ $scenario == unavailable || $scenario == retry_preflight && $q == 1 ]]; then result=''
      elif [[ $scenario != existing && $n == 0 ]]; then result="{\"return\":[$prev]}"
      elif [[ $scenario == missing && $n == 1 || $scenario == exhausted || $scenario == late && $q == 2 ]]; then result="{\"return\":[$prev]}"
      elif [[ $scenario == unknown || $scenario == transient && $q == 2 ]]; then result=''
      elif [[ $scenario == conflict ]]; then result=${result//false/true}
      elif [[ $scenario == wrong ]]; then result=${result/base-b/wrong}
      elif [[ $scenario == priorlost ]]; then result="{\"return\":[$item]}"
      fi ;;
    *) exit 4 ;;
  esac
  printf -v "$4" %s "$result"
}
for spec in ok:0:1 lost:0:1 empty:0:1 late:0:1 transient:0:1 missing:0:2 denied:1:1 restart:1:1 conflict:1:1 wrong:1:1 existing:1:0 priorlost:1:1 unknown:1:1 exhausted:1:2 unavailable:1:0 retry_preflight:0:1 fenced:1:1; do
  IFS=: read -r scenario expected writes <<<"$spec"
  : >"$work/adds"; : >"$work/queries"; : >"$work/events"
  wanted=30
  if [[ $scenario == ok ]];then FTCTL_XCOLO_QMP_TIMEOUT_SEC=45; wanted=45; else FTCTL_XCOLO_QMP_TIMEOUT_SEC=3;fi
  actual=0
  ftctl_xcolo_register_file_export vm peer base-b sdb base-a || actual=$?
  [[ "$actual" == "$expected" && $(wc -l < "$work/adds") == "$writes" ]] || { echo "FAIL $scenario rc=$actual";cat "$work/events";exit 1; }
  [[ $scenario == ok || $FTCTL_XCOLO_QMP_TIMEOUT_SEC == 3 ]]
  echo "PASS $scenario"
done
