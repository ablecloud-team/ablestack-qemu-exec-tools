#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

ftctl_xcolo_mirror_scan() {
  local vm="$1" phase="$2" generation path result="" rc=0
  local window offset total failure ack reason count
  local -a ports=()
  generation="$(ftctl_state_get "$vm" xcolo_overlay_generation 2>/dev/null || true)"
  generation="${generation:-prebuilt-$vm}"
  path="$(ftctl_state_path "$vm").mirror"
  if [[ "$phase" == active ]]; then
    ports+=("${FTCTL_XCOLO_MIRROR_PORT:-9003}" "${FTCTL_XCOLO_COMPARE_PORT:-9004}")
  fi
  result="$(timeout 10 python3 "${BASH_SOURCE[0]%/*}/xcolo_monitor.py" "$path" \
    "$(ftctl_xcolo_primary_qemu_log_path "$vm")" "$generation" "$phase" "${ports[@]}" 2>&1)" || rc=$?
  if [[ $rc != 0 || -z "$result" ]]; then
    if [[ "$phase" != inspect ]]; then
      ftctl_log_event colo xcolo.mirror_scan fail "$vm" "$rc" \
        "phase=$phase generation=$generation reason=log_check_unavailable"
    fi
    return 2
  fi
  if [[ "$phase" == inspect ]]; then
    [[ "$result" != none ]] || return 1
    printf '%s\n' "$result"
    return 0
  fi
  {
    read -r window offset total failure ack || return 2
    [[ "$offset" =~ ^[0-9]+$ && "$total" =~ ^[0-9]+$ && "$ack" =~ ^-?[0-9]+$ ]] || return 2
    while read -r reason count; do
      [[ -n "$reason" ]] || continue
      ftctl_log_event colo xcolo.primary_protocol_log_notice warn "$vm" "" \
        "notice=filter_mirror_send_failed generation=$generation phase=$phase window=$window role=primary channel=mirror0 reason=$reason count=$count total=$total offset=$offset"
    done
  } <<< "$result"
  if [[ "$phase" == active ]]; then
    ftctl_xcolo_monitor_delivery "$vm" "$generation" "$failure" "$ack"
    return $?
  fi
  [[ "$failure" == none ]]
}

ftctl_xcolo_assert_no_premigrate_filter_mirror_send() {
  local vm="$1" phase="${2:-before_migrate}" rc=0 reason mode=check
  case "$phase" in
    after_channel_attach|before_migrate) mode=arm ;;
    transfer) mode=transfer ;;
  esac
  ftctl_xcolo_mirror_scan "$vm" "$mode" || rc=$?
  if ((rc)); then
    reason=xcolo_filter_mirror_send_before_migrate
    if ((rc == 2)); then reason=xcolo_mirror_check_unavailable; fi
    ftctl_state_set "$vm" "last_error=$reason" "xcolo_premigrate_filter_mirror_send_phase=$phase" \
      "xcolo_protocol_failure_phase=premigrate_filter_mirror_send" "xcolo_premigrate_filter_mirror_send_failed=yes"
    ftctl_log_event colo xcolo.premigrate_filter_mirror_send fail "$vm" "$rc" "phase=$phase reason=$reason"
    return 1
  fi
  ftctl_state_set "$vm" "xcolo_premigrate_filter_mirror_send_failed=no" "xcolo_premigrate_filter_mirror_send_phase=$phase"
  ftctl_log_event colo xcolo.premigrate_filter_mirror_send ok "$vm" "" "phase=$phase"
}

# Only the cold primary is launched paused with this temporary input buffer.
# Drain through m0 *before* cont; never toggle the compare graph after migrate.
ftctl_xcolo_open_ingress() {
  local vm="$1" xml
  ftctl_xcolo_using_live_reprotection "$vm" && return 0
  xml="$(ftctl_state_get "$vm" primary_xml_generated 2>/dev/null || true)"
  [[ -f "$xml" ]] && grep -q 'filter-buffer,id=ftctl-ingress,' "$xml" || return 0
  if ! ftctl_xcolo_primary_channels_ready "$vm" ||
     ! ftctl_xcolo_qmp_require_ok "$FTCTL_PROFILE_PRIMARY_URI" "$vm" \
       '{"execute":"qom-set","arguments":{"path":"/objects/ftctl-ingress","property":"status","value":"off"}}' \
       colo primary.ingress_flush ||
     ! ftctl_xcolo_qmp_require_ok "$FTCTL_PROFILE_PRIMARY_URI" "$vm" \
       '{"execute":"object-del","arguments":{"id":"ftctl-ingress"}}' colo primary.ingress_remove; then
    ftctl_state_set "$vm" "last_error=xcolo_ingress_not_ready"
    ftctl_log_event colo xcolo.ingress fail "$vm" "" "reason=channel_or_buffer_unavailable"
    return 1
  fi
  ftctl_xcolo_assert_no_premigrate_filter_mirror_send "$vm" after_ingress_flush
}

ftctl_xcolo_mirror_transition() {
  local vm="$1" generation="$2" reason="$3" previous error
  previous="$(ftctl_state_get "$vm" xcolo_mirror_health 2>/dev/null || true)"
  error="$(ftctl_state_get "$vm" last_error 2>/dev/null || true)"
  if [[ "$reason" == healthy ]]; then
    if [[ "$previous" == degraded ]]; then
      ftctl_state_set "$vm" "xcolo_mirror_health=healthy"
      if [[ "$error" == xcolo_mirror_* ]]; then ftctl_state_set "$vm" last_error=; fi
      ftctl_log_event colo xcolo.mirror_recovered ok "$vm" "" \
        "generation=$generation role=primary phase=active channel=mirror0 reason=delivery_and_roles_verified"
    fi
    return 0
  fi
  if [[ "$previous" != degraded ]]; then
    ftctl_state_set "$vm" "xcolo_mirror_health=degraded" "xcolo_mirror_reason=$reason"
    if [[ -z "$error" ]]; then ftctl_state_set "$vm" "last_error=xcolo_mirror_$reason"; fi
    ftctl_log_event colo xcolo.mirror_degraded warn "$vm" "" \
      "generation=$generation role=primary phase=active channel=mirror0 reason=$reason"
  fi
  return 1
}

ftctl_xcolo_monitor_delivery() {
  local vm="$1" generation="$2" failure="$3" ack="$4" last secondary primary_role="" peer_role=""
  local rx="" prior_rx stalled=0 filter=""
  last="$(ftctl_state_get "$vm" xcolo_mirror_acked 2>/dev/null || true)"
  prior_rx="$(ftctl_state_get "$vm" xcolo_mirror_input 2>/dev/null || true)"
  # TAP tx_packets are host-to-guest packets. Never treat idle TCP as loss.
  rx="$(timeout 4 virsh -c "$FTCTL_PROFILE_PRIMARY_URI" domiflist "$vm" 2>/dev/null |
    awk '$1 ~ /^[a-zA-Z0-9_-]+$/ && NF >= 5 && $5 ~ /:/ { print $1; exit }' || true)"
  if [[ -n "$rx" && -r /sys/class/net/$rx/statistics/tx_packets ]]; then
    rx="$(cat "/sys/class/net/$rx/statistics/tx_packets" 2>/dev/null || true)"
  else
    rx=""
  fi
  if [[ "$failure" == none && $ack == -1 ]]; then failure=channel_disconnected; fi
  if [[ "$failure" == none ]]; then
    if ! ftctl_xcolo_qom_get_property "$FTCTL_PROFILE_PRIMARY_URI" "$vm" /objects/m0 status filter; then
      failure=filter_unconfirmed
    elif [[ "$filter" != on && "$filter" != true ]]; then
      failure=filter_inactive
    fi
  fi
  if [[ "$failure" == none && "$last" == "$ack" && "$rx" =~ ^[0-9]+$ && "$prior_rx" =~ ^[0-9]+$ && $rx -gt $prior_rx ]]; then
    stalled="$(ftctl_state_get "$vm" xcolo_mirror_stalled 2>/dev/null || true)"
    [[ "$stalled" =~ ^[0-9]+$ ]] || stalled=0
    stalled=$((stalled+1))
    if ((stalled >= 2)); then failure=input_without_ack; fi
  fi
  ftctl_state_set "$vm" "xcolo_mirror_acked=$ack" "xcolo_mirror_input=$rx" "xcolo_mirror_stalled=$stalled"
  if [[ "$failure" != none ]]; then
    ftctl_xcolo_mirror_transition "$vm" "$generation" "$failure"
    return $?
  fi
  if [[ "$(ftctl_state_get "$vm" xcolo_mirror_health 2>/dev/null || true)" == degraded ]]; then
    [[ "$last" =~ ^[0-9]+$ && $ack -gt $last ]] || return 1
    secondary="$(ftctl_xcolo_secondary_domain_name "$vm")"
    ftctl_xcolo_query_colo_mode "$FTCTL_PROFILE_PRIMARY_URI" "$vm" primary_role || return 1
    ftctl_xcolo_query_colo_mode "$FTCTL_PROFILE_SECONDARY_URI" "$secondary" peer_role || return 1
    [[ "$primary_role/$peer_role" == primary/secondary ]] || return 1
    ftctl_xcolo_primary_channels_ready "$vm" || return 1
    ftctl_xcolo_mirror_transition "$vm" "$generation" healthy
  fi
  return 0
}
