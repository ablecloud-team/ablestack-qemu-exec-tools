#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

# Policy and external observations are data, never shell configuration. Read
# from a pinned directory fd and replace complete documents in that directory.
hangctl__trusted_python() {
  local seconds="$1"
  shift
  {
    cat <<'PY'
import hashlib
import json
import os
import re
import stat
import sys
import time
from pathlib import Path
from uuid import UUID

BOOT = Path("/proc/sys/kernel/random/boot_id").read_text().strip()


class Invalid(Exception):
    pass


def require(ok, reason="invalid"):
    if not ok:
        raise Invalid(reason)


def uuid(text):
    return isinstance(text, str) and re.fullmatch(
        r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}", text) and UUID(text).int != 0


def digest(*values):
    return hashlib.sha256(json.dumps(values, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def distinct(pairs):
    require(len(dict(pairs)) == len(pairs), "duplicate_key")
    return dict(pairs)


def directory(path):
    require(path.is_absolute() and ".." not in path.parts and path.resolve(strict=True) == path, "unsafe_path")
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    info = os.fstat(fd)
    require(info.st_uid in (0, os.geteuid()) and not info.st_mode & 0o022, "unsafe_directory")
    return fd


def stamp(info):
    return [info.st_dev, info.st_ino, info.st_ctime_ns]


def load(folder, name, revisions=None):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=folder)
    with os.fdopen(fd, "rb") as f:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_uid in (0, os.geteuid()) and
                not info.st_mode & 0o077 and info.st_nlink == 1, "unsafe_file")
        require(0 < info.st_size <= 16384, "invalid_size")
        raw = f.read(16385)
        after = os.stat(name, dir_fd=folder, follow_symlinks=False)
        require(len(raw) == info.st_size and os.path.samestat(info, after)
                and info.st_ctime_ns == after.st_ctime_ns, "file_changed")
        if revisions is not None:
            revisions[name] = stamp(info)
        result = json.loads(raw, object_pairs_hook=distinct)
        require(isinstance(result, dict))
        return result


def save(folder, name, data):
    temp = "." + name + "." + os.urandom(8).hex()
    fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600, dir_fd=folder)
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(data, f, sort_keys=True, separators=(",", ":"))
            f.flush()
            os.fsync(fd)
        os.replace(temp, name, src_dir_fd=folder, dst_dir_fd=folder)
    finally:
        try:
            os.unlink(temp, dir_fd=folder)
        except FileNotFoundError:
            pass
PY
    cat
  } | timeout -k 1 "$seconds" python3 -I - "$@"
}

hangctl__policy_eval() {
  hangctl__trusted_python 4 "$1" "$2" "$3" "${4-}" \
    "${HANGCTL_POLICY_DIR:-/etc/ablestack/hangctl-policies}" \
    "${HANGCTL_AUTO_RECOVERY_ENABLED:-0}" "${HANGCTL_DRY_RUN-1}" \
    "${HANGCTL_CONFIRM_WINDOW_SEC-120}" "${HANGCTL_POLICY-default}" \
    "${HANGCTL_CONFIG_PATH:-}" "${HANGCTL_CONFIG_REVISION:-}" "${HANGCTL_WORKER_MAX_AGE_SEC-30}" "${HANGCTL_SAMPLE_MAX_AGE_SEC-90}" <<'PY'
operation, vm, identity, candidate, root, enabled, dry, window, label, config, initial_revision, max_age, max_gap = sys.argv[1:]
modes = ("observe", "manual", "auto")
types = ("standard", "large", "idle", "worker")
base = {"version", "expires_at", "type", "mode", "window_sec"}
binding = {"identity", "host_boot_id", "vm_uuid", "offering_uuid", "worker"}


def validate(document, keys):
    require(set(document) <= keys, "unknown_key")
    require(isinstance(document.get("version"), str) and
            re.fullmatch(r"[a-zA-Z0-9._-]{1,64}", document["version"]), "invalid_version")
    require(type(document.get("expires_at")) is int and
            0 < document["expires_at"] <= 253402300799, "invalid_expiry")
    require(document["expires_at"] > int(time.time()), "expired")
    require("mode" not in document or document["mode"] in modes, "invalid_mode")
    require("type" not in document or document["type"] in types, "unknown_type")
    duration = document.get("window_sec", 0)
    require(type(duration) is int and 0 <= duration <= 86400 and
            (duration or "window_sec" not in document), "invalid_window")
    if "offering_uuid" in document:
        require(uuid(document["offering_uuid"]), "invalid_offering")


def validate_offering(doc, offering):
    validate(doc, base | {"offering_uuid"})
    require(doc.get("offering_uuid") == offering and "mode" in doc and "type" in doc, "invalid_offering")


def check_global():
    if not config:
        require(not initial_revision, "global_config_changed")
        return None
    try:
        info = os.stat(config)
    except OSError:
        require(initial_revision in ("", "missing") and enabled != "1", "global_config_changed")
        return None
    revision = ":".join(map(str, stamp(info) + [info.st_size]))
    require(not initial_revision or initial_revision == revision, "global_config_changed")
    return revision


def resolve():
    uid, pid, ticks = identity.split(":")
    require(uuid(uid) and uuid(BOOT) and re.fullmatch(r"[1-9][0-9]*", pid)
            and re.fullmatch(r"[0-9]+", ticks) and re.fullmatch(r"[a-zA-Z0-9_.:-]+", vm), "bad_identity")
    require(re.fullmatch(r"[1-9][0-9]{0,4}", window) and int(window) <= 86400, "invalid_window")
    require(enabled in ("0", "1") and dry in ("0", "1"), "invalid_global")
    initial = check_global()
    folder = directory(Path(root))
    revisions = {}
    name = "vm-" + uid + ".json"
    if candidate:
        source = Path(candidate).absolute()
        record = load(directory(source.parent), source.name)
    else:
        record = load(folder, name, revisions)
    validate(record, base | binding)
    require(record.get("identity") == identity and record.get("host_boot_id") == BOOT
            and record.get("vm_uuid") == uid, "generation_mismatch")
    offer = {}
    offering = record.get("offering_uuid")
    if offering:
        offer = load(folder, "offering-" + offering + ".json", revisions)
        validate_offering(offer, offering)
    workload = record.get("type", offer.get("type"))
    mode = record.get("mode", offer.get("mode"))
    require(workload in types and mode in modes, "incomplete")
    if offer:
        require(offer["type"] == workload and modes.index(mode) <= modes.index(offer["mode"]),
                "offering_conflict")
    duration = max(int(window), 300 if workload == "large" else 0,
                   record.get("window_sec", 0), offer.get("window_sec", 0))
    cluster = node = node_name = "-"
    if workload == "worker":
        worker = record.get("worker")
        require(isinstance(worker, dict) and set(worker) == {"cluster_uid", "node_uid", "node_name"},
                "worker_binding")
        cluster, node, node_name = worker["cluster_uid"], worker["node_uid"], worker["node_name"]
        require(uuid(cluster) and uuid(node) and isinstance(node_name, str) and len(node_name) <= 253
                and all(re.fullmatch(r"[a-z0-9](?:[-a-z0-9]{0,61}[a-z0-9])?", part)
                        for part in node_name.split(".")), "worker_binding")
    else:
        require("worker" not in record, "worker_binding")
    effective = mode
    reason = "vm" if "mode" in record else "offering"
    if dry == "1":
        effective, reason = "observe", "dry_run"
    elif enabled != "1" and mode == "auto":
        effective, reason = "observe", "global_disabled"
    if operation == "publish":
        require(check_global() == initial, "global_config_changed")
        save(folder, name, record)
        revisions[name] = stamp(os.stat(name, dir_fd=folder, follow_symlinks=False))
    # A replacement, even a rollback to identical contents, revokes an old grant.
    for used, earlier in revisions.items():
        require(stamp(os.stat(used, dir_fd=folder, follow_symlinks=False)) == earlier, "file_changed")
    require(check_global() == initial, "global_config_changed")
    revisions["config"] = initial
    revision = digest(BOOT, identity, label, enabled, dry, duration, max_age, max_gap, record, offer, revisions)
    print(effective, mode, workload, duration, revision, cluster, node, node_name,
          "policy_reason=" + reason, "policy_source=" + ("vm" if "mode" in record else "offering"),
          "policy_expires_at=" + str(min(record["expires_at"], offer.get("expires_at", record["expires_at"]))))


try:
    if operation == "publish-offering":
        source = Path(candidate).absolute()
        record = load(directory(source.parent), source.name)
        require(uuid(identity), "invalid_offering")
        validate_offering(record, identity)
        check_global()
        save(directory(Path(root)), "offering-" + identity + ".json", record)
    else:
        resolve()
except (OSError, ValueError, TypeError, KeyError, Invalid, RecursionError) as error:
    reason = str(error) if isinstance(error, Invalid) else (
        "missing" if isinstance(error, FileNotFoundError) else "invalid")
    if operation != "resolve":
        sys.exit("policy rejected: " + reason)
    print("observe observe unknown 300", digest(BOOT, identity, label, enabled, dry, reason),
          "- - - policy_reason=" + reason)
PY
}

# These output variables are consumed by the detector, action gates and worker.sh.
# shellcheck disable=SC2034
hangctl_resolve_policy() {
  local result
  HANGCTL_EFFECTIVE_MODE=observe
  HANGCTL_REQUESTED_MODE=observe
  HANGCTL_EFFECTIVE_TYPE=unknown
  HANGCTL_EFFECTIVE_WINDOW=300
  HANGCTL_POLICY_VERSION=unavailable
  HANGCTL_POLICY_DETAIL='policy_reason=resolution_failed'
  HANGCTL_WORKER_REQUIRED=0
  HANGCTL_WORKER_CLUSTER_UID=-
  HANGCTL_WORKER_NODE_UID=-
  HANGCTL_WORKER_NODE_NAME=-
  if result="$(hangctl__policy_eval resolve "${1-}" "${2-}" 2>/dev/null)" && [[ -n "$result" ]]; then
    read -r HANGCTL_EFFECTIVE_MODE HANGCTL_REQUESTED_MODE HANGCTL_EFFECTIVE_TYPE \
      HANGCTL_EFFECTIVE_WINDOW HANGCTL_POLICY_VERSION HANGCTL_WORKER_CLUSTER_UID \
      HANGCTL_WORKER_NODE_UID HANGCTL_WORKER_NODE_NAME HANGCTL_POLICY_DETAIL <<< "$result"
    [[ "$HANGCTL_EFFECTIVE_TYPE" != worker ]] || HANGCTL_WORKER_REQUIRED=1
  fi
  HANGCTL_POLICY_DETAIL+=" effective_mode=$HANGCTL_EFFECTIVE_MODE requested_mode=$HANGCTL_REQUESTED_MODE workload=$HANGCTL_EFFECTIVE_TYPE window_sec=$HANGCTL_EFFECTIVE_WINDOW"
}

hangctl_policy_status() {
  local vm="${1-}" identity="${2:-}"
  [[ -n "$identity" ]] || identity="$(hangctl_qemu_identity "$vm")" || identity=''
  hangctl_resolve_policy "$vm" "$identity"
  printf '%s policy_version=%s\n' "$HANGCTL_POLICY_DETAIL" "$HANGCTL_POLICY_VERSION"
}

hangctl_publish_policy() {
  # VM IDENTITY candidate.json
  hangctl__policy_eval publish "$1" "$2" "$3"
}

hangctl_publish_offering_policy() {
  # OFFERING_UUID candidate.json
  hangctl__policy_eval publish-offering '' "$1" "$2"
}
