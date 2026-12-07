#!/usr/bin/env bash
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements. See the NOTICE file
# distributed with this work for additional information.

ftctl_dr_source_migration_error() {
  local plan="$1" run="$2" phase="$3" code="$4" retryable="$5" message="$6"
  jq -nc --arg plan "$plan" --arg run "$run" --arg phase "$phase" \
    --arg code "$code" --arg message "$message" --argjson retryable "$retryable" \
    '{command:"dr-source-migration-check",schemaVersion:1,contractVersion:"dr-source-migration-v1",
      planUuid:$plan,runUuid:$run,phase:$phase,result:"error",ready:false,
      retryable:$retryable,error_code:$code,message:$message}'
  return 79
}

ftctl_dr_source_migration_worker() (
  local plan="$1" run="$2" artifact="$3" phase="$4"
  local profile status ack expected_pause expected_epoch observed_epoch generation source_vm instance checkpoint
  local active_pid active_epoch device map_device snapshot baseline baselines='{}' baseline_devices='{}'
  local new_generation evidence tool

  profile="$(ftctl_dr_runtime_profile_path "$plan")"
  status="$(ftctl_dr_runtime_status_path "$plan")"
  ack="$(ftctl_dr_scheduler_control_ack_path "$plan")"
  source_vm="$(jq -er '.sourceVmUuid' "$artifact")" || return 79
  instance="$(jq -er '.sourceInstanceName' "$artifact")" || return 79
  checkpoint="$(jq -er '.checkpointRef' "$artifact")" || return 79
  expected_epoch="$(jq -er '.authorityGeneration' "$artifact")" || return 79
  expected_pause="$(jq -er '.pauseRunUuid | strings | select(length>0)' "$artifact")" || {
    ftctl_dr_source_migration_error "$plan" "$run" "$phase" DR_MIGRATION_CONTRACT_INVALID false \
      "The replication pause Run is required"
    return $?
  }

  observed_epoch="$(ftctl_dr_runtime_state_get_from_path "$status" cloud_authority_generation)"
  if [[ ! -f "$profile" || "$(ftctl_dr_runtime_profile_value "$profile" source.externalRef)" != "$source_vm" \
      || "$(ftctl_dr_runtime_profile_value "$profile" source.instanceName)" != "$instance" \
      || "$(ftctl_dr_runtime_state_get_from_path "$status" active_side)" == TARGET \
      || ( -n "$observed_epoch" && "$observed_epoch" != "$expected_epoch" ) ]]; then
    ftctl_dr_source_migration_error "$plan" "$run" "$phase" DR_MIGRATION_AUTHORITY_CHANGED false \
      "The local worker no longer owns this Plan and source VM"
    return $?
  fi

  generation="$(ftctl_dr_scheduler_control_generation "$plan")"
  if [[ "$phase" == ABORT ]]; then
    if [[ "$(ftctl_dr_scheduler_control_command "$plan")" == run ]]; then
      evidence='{"resumed":true}'
    elif [[ "$(ftctl_dr_scheduler_control_command "$plan")" == pause \
        && "$(ftctl_dr_scheduler_control_value "$plan" reason)" == source-migration \
        && "$(ftctl_dr_scheduler_control_value "$plan" owner_run)" == "$expected_pause" ]] \
        && ftctl_dr_scheduler_active_worker_valid "$plan" ""; then
      new_generation="$(ftctl_dr_scheduler_control_set "$plan" run \
        source-migration-aborted "$expected_pause" false "$generation")" || {
        ftctl_dr_source_migration_error "$plan" "$run" "$phase" DR_MIGRATION_AUTHORITY_CHANGED true \
          "The migration pause was superseded before it could be released"
        return $?
      }
      evidence="$(jq -nc --argjson generation "$new_generation" '{controlGeneration:$generation,resumed:true}')"
    else
      ftctl_dr_source_migration_error "$plan" "$run" "$phase" DR_MIGRATION_AUTHORITY_CHANGED false \
        "The requested Run does not own a resumable migration pause"
      return $?
    fi
    jq -nc --arg plan "$plan" --arg run "$run" --argjson evidence "$evidence" \
      '{command:"dr-source-migration-check",schemaVersion:1,contractVersion:"dr-source-migration-v1",
        planUuid:$plan,runUuid:$run,phase:"ABORT",result:"ok",ready:true,retryable:false,evidence:$evidence}'
    return $?
  fi
  if [[ "$phase" == QUIESCE && "$(ftctl_dr_scheduler_control_command "$plan")" == run ]]; then
    if ! ftctl_dr_scheduler_active_worker_valid "$plan" "" \
        || ! ftctl_dr_scheduler_lock_acquire "$plan" cycle 202 0 "source-migration:$run"; then
      ftctl_dr_source_migration_error "$plan" "$run" "$phase" DR_MIGRATION_WORKER_BUSY true \
        "The source worker is active in a replication cycle"
      return $?
    fi
    if [[ "$(ftctl_dr_runtime_state_get_from_path "$status" latest_completed_checkpoint_ref)" != "$checkpoint" ]]; then
      ftctl_dr_source_migration_error "$plan" "$run" "$phase" DR_MIGRATION_CHECKPOINT_CHANGED true \
        "The last durable checkpoint changed before the pause"
      return $?
    fi
    generation="$(ftctl_dr_scheduler_control_set "$plan" pause source-migration "$expected_pause" false "$generation")" || {
      ftctl_dr_source_migration_error "$plan" "$run" "$phase" DR_MIGRATION_AUTHORITY_CHANGED true \
        "The source worker control generation changed before the pause"
      return $?
    }
    ftctl_dr_scheduler_lock_release "$plan" cycle 202
    if ! ftctl_dr_scheduler_wait_for_ack "$plan" "$generation" PAUSED 20 "$expected_pause"; then
      ftctl_dr_source_migration_error "$plan" "$run" "$phase" DR_MIGRATION_WORKER_BUSY true \
        "The source worker has not acknowledged the migration pause"
      return $?
    fi
  fi
  if [[ "$(ftctl_dr_scheduler_control_command "$plan")" != pause \
      || "$(ftctl_state_read_kv "$ack" generation 2>/dev/null)" != "$generation" \
      || "$(ftctl_state_read_kv "$ack" request_run_uuid 2>/dev/null)" != "$expected_pause" \
      || "$(ftctl_state_read_kv "$ack" state 2>/dev/null)" != PAUSED \
      || "$(ftctl_state_read_kv "$ack" cycle_state 2>/dev/null)" != IDLE \
      || -s "$(ftctl_dr_checkpoint_pending_path "$plan")" ]]; then
    ftctl_dr_source_migration_error "$plan" "$run" "$phase" DR_MIGRATION_WORKER_BUSY true \
      "The source replication worker has not drained the requested pause"
    return $?
  fi
  if ftctl_dr_scheduler_active_worker_valid "$plan" ""; then
    active_pid="$(ftctl_dr_scheduler_active_value "$plan" pid)"
    active_epoch="$(ftctl_dr_scheduler_active_value "$plan" lease_epoch)"
    if [[ "$(ftctl_state_read_kv "$ack" worker_pid 2>/dev/null)" != "$active_pid" \
        || "$(ftctl_state_read_kv "$ack" lease_epoch 2>/dev/null)" != "$active_epoch" ]]; then
      ftctl_dr_source_migration_error "$plan" "$run" "$phase" DR_MIGRATION_WORKER_BUSY true \
        "A newer worker has not acknowledged the migration pause"
      return $?
    fi
  fi
  if [[ "$(ftctl_dr_runtime_state_get_from_path "$status" latest_completed_checkpoint_ref)" != "$checkpoint" ]]; then
    ftctl_dr_source_migration_error "$plan" "$run" "$phase" DR_MIGRATION_CHECKPOINT_CHANGED true \
      "The last durable checkpoint changed before the pause completed"
    return $?
  fi

  if [[ "$phase" == RETIRE ]]; then
    if [[ "$(jq -r '.worker.controlGeneration // empty' "$artifact")" != "$generation" ]]; then
      ftctl_dr_source_migration_error "$plan" "$run" "$phase" DR_MIGRATION_AUTHORITY_CHANGED false \
        "The former worker lease changed before retirement"
      return $?
    fi
    new_generation="$(ftctl_dr_scheduler_control_set "$plan" stop \
      remote-source-target-suppressed "" false "$generation")" || {
      ftctl_dr_source_migration_error "$plan" "$run" "$phase" DR_MIGRATION_AUTHORITY_CHANGED true \
        "The former worker control generation changed"
      return $?
    }
    evidence="$(jq -nc --argjson generation "$new_generation" '{controlGeneration:$generation,retired:true}')"
  else
    if jq -e '.disks[] | select(.sourceType=="rbd")' "$artifact" >/dev/null; then
      tool="${BASH_SOURCE[0]%/*}/dr_source_migration.py"
      baseline_devices="$(python3 "$tool" "$plan" "$run" "$artifact" rbd-baseline-devices \
        "$(ftctl_dr_ablestack_disk_map_path "$plan")")" || {
        printf '%s\n' "$baseline_devices"
        return 79
      }
    fi
    while IFS=$'\t' read -r device map_device; do
      baseline="$(ftctl_dr_ablestack_baseline_path "$plan" "$map_device")"
      snapshot="$(head -n 1 "$baseline" 2>/dev/null || true)"
      if [[ -z "$snapshot" ]]; then
        ftctl_dr_source_migration_error "$plan" "$run" "$phase" DR_MIGRATION_RESEED_REQUIRED false \
          "The replication worker has no recorded RBD baseline snapshot for this disk"
        return $?
      fi
      baselines="$(jq -c --arg device "$device" --arg snapshot "$snapshot" '.[$device]=$snapshot' <<< "$baselines")" || return $?
    done < <(jq -r 'to_entries[] | [.key,.value] | @tsv' <<< "$baseline_devices")
    evidence="$(jq -nc --arg plan "$plan" --arg run "$run" --arg vm "$source_vm" --arg instance "$instance" \
      --arg checkpoint "$checkpoint" --argjson epoch "$expected_epoch" --argjson generation "$generation" \
      --argjson baselines "$baselines" --argjson baselineDevices "$baseline_devices" \
      '{planUuid:$plan,runUuid:$run,sourceVmUuid:$vm,sourceInstanceName:$instance,authorityGeneration:$epoch,
        checkpointRef:$checkpoint,controlGeneration:$generation,rbdBaselines:$baselines,rbdBaselineDevices:$baselineDevices}')"
  fi
  jq -nc --arg plan "$plan" --arg run "$run" --arg phase "$phase" --argjson evidence "$evidence" \
    '{command:"dr-source-migration-check",schemaVersion:1,contractVersion:"dr-source-migration-v1",
      planUuid:$plan,runUuid:$run,phase:$phase,result:"ok",ready:true,retryable:false,evidence:$evidence}'
)

ftctl_dr_source_migration_check() (
  local plan="$1" run="$2" artifact="$3" phase tool result rc=0 owner_lock device snapshot baseline tmp
  tool="${BASH_SOURCE[0]%/*}/dr_source_migration.py"
  ftctl_dr_runtime_require_plan "$plan" && ftctl_dr_runtime_require_run "$run" || return 2
  [[ -f "$artifact" ]] || return 2
  phase="$(jq -r '.phase // empty' "$artifact")" || return 2
  if [[ -f "$(ftctl_dr_runtime_release_tombstone_path "$plan")" ]]; then
    ftctl_dr_source_migration_error "$plan" "$run" "$phase" DR_MIGRATION_AUTHORITY_CHANGED false \
      "This Plan was released on the host"
    return $?
  fi
  case "$phase" in
    QUIESCE|DRAINED|RETIRE|ABORT)
      python3 "$tool" "$plan" "$run" "$artifact" validate || return $?
      ftctl_dr_source_migration_worker "$plan" "$run" "$artifact" "$phase"
      return $?
      ;;
    CAPTURE|VERIFY)
      result="$(python3 "$tool" "$plan" "$run" "$artifact")" || rc=$?
      if [[ "$rc" != 0 ]]; then printf '%s\n' "$result"; return "$rc"; fi
      ;;
    *)
      ftctl_dr_source_migration_error "$plan" "$run" "$phase" DR_MIGRATION_CONTRACT_INVALID false \
        "Migration phase is invalid"
      return $?
      ;;
  esac
  if [[ "$phase" == VERIFY && "$(jq -r '.prepareWorker // false' "$artifact")" == true ]]; then
    owner_lock="$(ftctl_dr_scheduler_owner_lock_path "$plan")"
    ftctl_ensure_dir "$(dirname "$owner_lock")" "0755" || return $?
    exec 205>"$owner_lock"
    if ! flock -n 205; then
      ftctl_dr_source_migration_error "$plan" "$run" "$phase" DR_MIGRATION_WORKER_BUSY true \
        "Another replication worker already owns the destination host"
      return $?
    fi
    while IFS=$'\t' read -r device snapshot; do
      baseline="$(ftctl_dr_ablestack_baseline_path "$plan" "$device")"
      ftctl_ensure_dir "$(dirname "$baseline")" "0755" || return $?
      tmp="$(mktemp "$(dirname "$baseline")/.migration-baseline.XXXXXX")" || return $?
      printf '%s\n' "$snapshot" > "$tmp" && mv -f -- "$tmp" "$baseline" || return $?
    done < <(jq -r '.evidence.disks|to_entries[]|select(.value.sourceType=="rbd")|
       [(.value.baselineDevice // .key),.value.snapshot]|@tsv' <<< "$result")
  fi
  printf '%s\n' "$result"
)
