#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

# Use a per-scan marker because scan callbacks run in subshells.  A marker
# grants only permission to collect another sample, never to act on the VM.
hangctl_focus_set() {
  local vm="${1-}" identity="${2-}" start="${HANGCTL_SCAN_START:-}" dir tmp
  [[ "$vm" =~ ^[a-zA-Z0-9_.:-]+$ && -n "${HANGCTL_STATE_DIR:-}" &&
     "$start" =~ ^[0-9]+$ && "$identity" =~ ^[a-f0-9-]{36}:[1-9][0-9]*:[0-9]+$ ]] || return 0
  # The first pass owns enrolment. A poll must not revive a superseded scan.
  [[ -z "${HANGCTL_FOCUS_IDENTITY:-}" ]] || return 0
  dir="$HANGCTL_STATE_DIR/focus"
  (umask 077; mkdir "$dir" 2>/dev/null) || [[ -d "$dir" && ! -L "$dir" ]] || return 1
  tmp=$(mktemp "$dir/.new.XXXXXXXX") || return 1
  if ! printf '%s %s %s %s\n' "$(< /proc/sys/kernel/random/boot_id)" "$start" \
        "${HANGCTL_SCAN_ID:-scan}" "$identity" > "$tmp" ||
     ! mv -fT -- "$tmp" "$dir/$vm.pending"; then
    rm -f -- "$tmp"
    return 1
  fi
}

hangctl__focus_marker() {
  local vm="$1" boot scan id identity extra file
  [[ "$vm" =~ ^[a-zA-Z0-9_.:-]+$ ]] || return 1
  file="$HANGCTL_STATE_DIR/focus/$vm.pending"
  [[ -f "$file" && ! -L "$file" ]] || return 1
  read -r boot scan id identity extra 2>/dev/null < "$file" || return 1
  [[ -z "$extra" && "$boot" == "$(< /proc/sys/kernel/random/boot_id)" &&
     "$scan" == "$HANGCTL_SCAN_START" && "$id" == "${HANGCTL_SCAN_ID:-scan}" &&
     "$identity" =~ ^[a-f0-9-]{36}:[1-9][0-9]*:[0-9]+$ ]] || return 1
  printf '%s' "$identity"
}

hangctl_focus_clear() {
  local vm="${1-}"
  [[ "$vm" =~ ^[a-zA-Z0-9_.:-]+$ && -n "${HANGCTL_STATE_DIR:-}" ]] || return 0
  if [[ -n "${HANGCTL_FOCUS_IDENTITY:-}" ]]; then
    [[ "$(hangctl__focus_marker "$vm")" == "$HANGCTL_FOCUS_IDENTITY" ]] || return 0
  fi
  rm -f -- "$HANGCTL_STATE_DIR/focus/$vm.pending"
}

hangctl__focus_poll() (
  local vm="$1" tick="$2" dir="$HANGCTL_STATE_DIR/focus" worker actual
  local HANGCTL_FOCUS_IDENTITY
  exec {worker}>"$dir/$vm.worker" || return 1
  flock -n "$worker" || return 0
  HANGCTL_FOCUS_IDENTITY=$(hangctl__focus_marker "$vm") || return 0
  if ! actual=$(hangctl_qemu_identity "$vm") || [[ "$actual" != "$HANGCTL_FOCUS_IDENTITY" ]]; then
    hangctl_focus_clear "$vm"
    hangctl_log_event detect focus.skip skip "$vm" '' '' 'reason=stale_identity'
    return 0
  fi
  [[ "$(hangctl__focus_marker "$vm")" == "$actual" ]] || return 0
  if (( tick % 2 == 0 )); then
    hangctl_detect_probe_maybe_act_one_vm "$vm" 1
  else
    hangctl_with_operation_lock "$vm" hangctl_focus_activity_locked
  fi
)

hangctl__focus_batch() (
  local slot="$1" workers="$2" tick="$3" deadline="$4" fd now i
  shift 4
  local -a names=("$@")
  # A slow VM can use one slot, but cannot delay the next tick in other slots.
  exec {fd}>"$HANGCTL_STATE_DIR/focus/slot-$slot.lock" || return 1
  flock -n "$fd" || return 0
  for ((i=slot; i<${#names[@]}; i+=workers)); do
    now=$(hangctl_mono_sec) || return 1
    (( now >= HANGCTL_SCAN_START && now <= deadline && now <= HANGCTL_SCAN_START + 50 )) || break
    hangctl__focus_poll "${names[i]}" "$tick" || \
      hangctl_log_event detect focus.skip fail "${names[i]}" '' '' 'reason=probe_failed'
  done
)

# scan only, after the global lock is released. No descriptor from the
# operation guard or a focus worker is held by the process doing the sleeps.
hangctl_focus_run() (
  local workers="${HANGCTL_FOCUS_MAX_WORKERS:-4}" vm tick due now slot
  local -a pending=()
  [[ "${HANGCTL_SCAN_START:-}" =~ ^[0-9]+$ && -n "${HANGCTL_STATE_DIR:-}" ]] || return 0
  [[ "$workers" =~ ^([1-9]|1[0-6])$ ]] || workers=4
  [[ -d "$HANGCTL_STATE_DIR/focus" && ! -L "$HANGCTL_STATE_DIR/focus" ]] || return 0
  for vm in "$@"; do
    if hangctl__focus_marker "$vm" >/dev/null; then pending+=("$vm"); fi
  done
  (( ${#pending[@]} > 0 )) || return 0
  for ((tick=1; tick<=10; tick++)); do
    now=$(hangctl_mono_sec) || break
    (( now >= HANGCTL_SCAN_START )) || break
    due=$((HANGCTL_SCAN_START + 5 * tick))
    (( now <= due )) || continue
    if (( now < due )); then
      sleep "$((due - now))" || break
    fi
    local -a current=()
    for vm in "${pending[@]}"; do
      if hangctl__focus_marker "$vm" >/dev/null; then current+=("$vm"); fi
    done
    (( ${#current[@]} > 0 )) || break
    pending=("${current[@]}")
    for ((slot=0; slot<workers && slot<${#pending[@]}; slot++)); do
      hangctl__focus_batch "$slot" "$workers" "$tick" "$((due + 4))" "${pending[@]}" </dev/null &
    done
  done
  wait
)
