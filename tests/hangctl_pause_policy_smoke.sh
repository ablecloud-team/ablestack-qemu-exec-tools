#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
for lib in config state_cache libvirt_wrap detect actions; do
  source "$ROOT/lib/hangctl/$lib.sh"
done
hangctl_config_init_defaults
HANGCTL_STATE_DIR="$tmp/state"
mkdir -p "$HANGCTL_STATE_DIR"
HANGCTL_OPERATION_ROOT="$tmp/operations"
identity="11111111-1111-1111-1111-111111111111:1234:1"
dom_rc=0
job_rc=0
job_text='Job type: None'
fail() { echo "FAIL: $*" >&2; exit 1; }
hangctl_log_event() { printf '%s %s\n' "$2" "${7-}" >> "$tmp/events"; }
hangctl_new_incident_id() { echo pause-check; }
hangctl_qemu_identity() { echo "$identity"; }
hangctl_ftctl_guard_should_skip_action() { return 1; }
unexpected() { echo "$*" >> "$tmp/unexpected"; return 1; }
hangctl_probe_qmp_query_status() { unexpected qmp; }
hangctl_collect_evidence_pre_action() { unexpected evidence; }
hangctl_collect_dump_pre_action() { unexpected dump; }
kill() { unexpected signal; }

hangctl_virsh() {
  local -n output="$2" errors="$3" status="$4"
  errors=''
  case "$*" in
    *domuuid*) output="${identity%%:*}"; status=0 ;;
    *domstate*) output="$dom_text"; status="$dom_rc" ;;
    *domjobinfo*) output="$job_text"; status="$job_rc" ;;
    *) unexpected "$*" ;;
  esac
  return "$status"
}

expect_policy() {
  local expected="$1" observed detail domain verdict
  dom_text="$2"
  hangctl_probe_operation test-vm observed detail domain
  case "$observed" in
    ACTIVE) verdict=PROTECTED ;;
    NONE) verdict="$(hangctl_classify_protection "$domain")" ;;
    *) verdict=UNKNOWN ;;
  esac
  [[ "$verdict" == "$expected" ]] || fail "$dom_text: expected $expected, got $verdict ($detail)"
}

expect_policy PROTECTED 'paused (user)'
expect_policy STORAGE_DEGRADED 'paused (disk error)'
expect_policy STORAGE_DEGRADED 'paused (I/O error)'
for reason in 'paused' 'paused (unknown)' 'paused (watchdog)' 'paused (other)' \
              'paused (user' 'running-bad' 'running (booted) extra' '' $'running (booted)\npaused (user)'; do
  expect_policy UNKNOWN "$reason"
done
for reason in 'running' 'running (booted)' 'running (unpaused)' 'running (from snapshot)' 'running (migrated)'; do
  expect_policy NONE "$reason"
done
for rc in 0 143; do
  job_rc="$rc"
  for reason in saving snapshot 'creating snapshot' 'from snapshot' restoring backup \
                dump dumping migration migrating in-migration post-copy 'post-copy failed'; do
    expect_policy PROTECTED "paused ($reason)"
  done
  expect_policy PROTECTED 'running (post-copy)'
  expect_policy PROTECTED 'running (post-copy failed)'
done
expect_policy UNKNOWN 'running (booted)'
job_rc=0
dom_rc=143
expect_policy UNKNOWN 'running (booted)'
dom_rc=0
job_text=''
expect_policy UNKNOWN 'running (booted)'
job_text=$'Job type: None\nOperation: Backup'
expect_policy PROTECTED 'running (booted)'
job_text='Job type: None'

# The action path must independently guard a VM paused after detection.
cache="$(hangctl_state__path test-vm)"
for age in 301 3601; do
  hangctl_state__write_kv_all "$cache" operation_state=NONE "first_suspect_ts=$(($(date +%s)-age))"
  dom_text='paused (user)'
  hangctl_action_handle_confirmed_vm test-vm qmp_no_response running "$age" '' "$identity"
  [[ ! -s "$tmp/unexpected" ]] || fail "paused VM reached $(cat "$tmp/unexpected")"
  grep -q 'domain_PROTECTED' "$tmp/events" || fail 'missing pause guard'
  [[ "$(hangctl_state_suspect_duration test-vm)" == 0 ]] || fail 'suspicion survived protection'
  expect_policy NONE 'running (unpaused)'
  hangctl_state_observe_operation test-vm NONE
  hangctl_state_begin_suspect test-vm
  (( $(hangctl_state_suspect_duration test-vm) < 5 )) || fail 'resume inherited old evidence'
done
echo 'hangctl pause policy smoke: ok'
