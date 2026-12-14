#!/usr/bin/env bash
# ---------------------------------------------------------------------
# Copyright 2026 ABLECLOUD
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
# ---------------------------------------------------------------------

# The kernel uptime clock is independent of guest time and wall-clock steps.
hangctl_mono_ms() {
  local up frac
  read -r up _ </proc/uptime || return 1
  [[ "$up" =~ ^[0-9]+\.[0-9]+$ ]] || return 1
  frac="${up#*.}000"
  printf '%d\n' "$(( ${up%.*} * 1000 + 10#${frac:0:3} ))"
}

hangctl_mono_sec() {
  local stamp
  stamp=$(hangctl_mono_ms) || return 1
  echo "$((stamp / 1000))"
}

hangctl_atomic_record() {
  local path="$1" tmp
  shift
  tmp=$(mktemp -- "$path.XXXXXX") || return 1
  if ! printf '%s\n' "$*" >"$tmp" || ! mv -fT -- "$tmp" "$path"; then
    rm -f -- "$tmp"
    return 1
  fi
}

hangctl_clear_liveness() {
  local name="$1"
  [[ "$name" =~ ^[a-zA-Z0-9_.:-]+$ && -n "${HANGCTL_STATE_DIR:-}" ]] || return 1
  # A stale suspicion must never survive a protected operation or a lost lock.
  # Recovery claims have a separate lifetime and are not touched here.
  rm -f -- "$HANGCTL_STATE_DIR/$name.liveness" "$HANGCTL_STATE_DIR/$name.activity" \
    "$HANGCTL_STATE_DIR/$name.guest" "$HANGCTL_STATE_DIR/$name.worker" || return 1
  hangctl_focus_clear "$name"
}

hangctl_boot_id() {
  cat /proc/sys/kernel/random/boot_id
}

# A fresh sample must belong to the same host boot, domain, process and policy.
# Never source a state file. Unknown layouts and bad clocks start a clean window.
hangctl_timeline_read() {
  local vm="$1" identity="$2" now="$3" revision="$4"
  local record="$HANGCTL_STATE_DIR/$vm.liveness" line boot saved gen policy
  local last first failures since confirmations active prior incident extra n
  HANGCTL_FIRST_FAILURE=0
  HANGCTL_FAILURES=0
  HANGCTL_HALT_SINCE=0
  HANGCTL_CONFIRMATIONS=0
  HANGCTL_LAST_ACTIVITY=0
  HANGCTL_PREVIOUS_STATE=UNKNOWN
  HANGCTL_INCIDENT_ID=''
  HANGCTL_PREV_SAMPLE=0
  HANGCTL_BOOT_ID=$(hangctl_boot_id) || return 1
  [[ "$now" =~ ^[1-9][0-9]{0,11}$ && "$HANGCTL_BOOT_ID" =~ ^[a-f0-9-]{36}$ ]] || return 1
  [[ -f "$record" && ! -L "$record" ]] || return 0
  IFS= read -r line < "$record" || return 0
  read -r saved boot gen policy last first failures since confirmations active prior incident extra <<< "$line"
  [[ "$saved" == v1 && "$boot" == "$HANGCTL_BOOT_ID" && "$gen" == "$identity" &&
     "$policy" == "$revision" && -z "$extra" && "$prior" =~ ^[A-Z_]+$ &&
     "$incident" =~ ^[a-zA-Z0-9_.-]+$ ]] || return 0
  for n in "$last" "$first" "$failures" "$since" "$confirmations" "$active"; do
    [[ "$n" =~ ^(0|[1-9][0-9]{0,11})$ ]] || return 0
  done
  (( last <= now && now-last <= HANGCTL_SAMPLE_MAX_AGE_SEC && first<=last &&
     since<=last && active<=last && confirmations<=failures )) || return 0
  if (( since )); then
    (( first>0 && first<=since && active<=since && failures>0 )) || return 0
  elif (( confirmations )); then
    return 0
  fi
  HANGCTL_FIRST_FAILURE=$first
  HANGCTL_FAILURES=$failures
  HANGCTL_HALT_SINCE=$since
  HANGCTL_CONFIRMATIONS=$confirmations
  HANGCTL_LAST_ACTIVITY=$active
  HANGCTL_PREVIOUS_STATE=$prior
  HANGCTL_PREV_SAMPLE=$last
  if [[ "$incident" != '-' ]]; then HANGCTL_INCIDENT_ID="$incident"; fi
}

hangctl_timeline_write() {
  local vm="$1" identity="$2" now="$3" revision="$4" state="$5"
  hangctl_atomic_record "$HANGCTL_STATE_DIR/$vm.liveness" v1 "$HANGCTL_BOOT_ID" "$identity" \
    "$revision" "$now" "$HANGCTL_FIRST_FAILURE" "$HANGCTL_FAILURES" "$HANGCTL_HALT_SINCE" \
    "$HANGCTL_CONFIRMATIONS" "$HANGCTL_LAST_ACTIVITY" "$state" "${HANGCTL_INCIDENT_ID:--}"
}

# Input is a classification of a new full sample, never a cached QMP result.
hangctl_timeline_advance() {
  local now="$1" lost="$2" signal="$3" window="$4"
  HANGCTL_QMP_AGE=0
  HANGCTL_STOPPED_AGE=0
  if [[ "$lost" == 1 ]]; then
    (( HANGCTL_FIRST_FAILURE > 0 )) || HANGCTL_FIRST_FAILURE=$now
    if (( now > HANGCTL_PREV_SAMPLE )); then
      HANGCTL_FAILURES=$((HANGCTL_FAILURES+1))
    fi
    HANGCTL_QMP_AGE=$((now-HANGCTL_FIRST_FAILURE))
  else
    HANGCTL_FIRST_FAILURE=0
    HANGCTL_FAILURES=0
  fi
  if [[ "$signal" != STOPPED || "$lost" != 1 ]]; then
    HANGCTL_HALT_SINCE=0
    HANGCTL_CONFIRMATIONS=0
    if [[ "$signal" == ACTIVE ]]; then HANGCTL_LAST_ACTIVITY=$now; fi
    return 0
  fi
  (( HANGCTL_HALT_SINCE > 0 )) || HANGCTL_HALT_SINCE=$now
  HANGCTL_STOPPED_AGE=$((now-HANGCTL_HALT_SINCE))
  if (( HANGCTL_FAILURES >= 3 && HANGCTL_STOPPED_AGE >= window &&
        now > HANGCTL_PREV_SAMPLE )); then
    HANGCTL_CONFIRMATIONS=$((HANGCTL_CONFIRMATIONS+1))
  fi
}
