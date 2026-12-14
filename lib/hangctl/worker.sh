#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0

# Requires policy.sh. The scanner only consumes local observations. A separate
# producer performs bounded read-only API requests outside the VM action lock.
hangctl__worker_eval() {
  local limit=4
  [[ "$1" != publish ]] || limit=18
  hangctl__trusted_python "$limit" "$1" "$2" "$3" "${4-}" \
    "${HANGCTL_WORKER_DIR:-/run/ablestack-vm-hangctl/workers}" "${HANGCTL_STATE_DIR:-}" \
    "${HANGCTL_POLICY_VERSION:-}" "${HANGCTL_WORKER_CLUSTER_UID:-}" \
    "${HANGCTL_WORKER_NODE_UID:-}" "${HANGCTL_WORKER_NODE_NAME:-}" \
    "${HANGCTL_WORKER_MAX_AGE_SEC-30}" "${HANGCTL_SAMPLE_MAX_AGE_SEC-90}" \
    "${HANGCTL_EFFECTIVE_WINDOW-120}" <<'PY'
import datetime
import subprocess

(operation, vm, identity, option, folder, state, version, cluster, node, node_name,
 max_age, max_gap, window) = sys.argv[1:]
context = option if operation == "publish" else ""
recheck_id = option if operation == "sample" else ""
uid = identity.partition(":")[0]
filename = uid + ".json"
binding = dict(vm_uuid=uid, host_boot_id=BOOT, identity=identity, policy_version=version,
               cluster_uid=cluster, node_uid=node, node_name=node_name)
protected = {"drain", "maintenance"}
errors = {"api_unavailable", "access_denied", "network_unavailable", "api_timeout",
          "identity_changed", "invalid_response", "not_found"}


def timestamp(value):
    # Kubernetes Lease renewTime is UTC MicroTime. Only compare successive
    # renewals, never subtract this wall clock from a host timestamp.
    require(isinstance(value, str) and re.fullmatch(
        r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,6})?Z", value))
    return datetime.datetime.fromisoformat(value[:-1])


def clock():
    return time.monotonic_ns() // 1_000_000


def get(path):
    args = ["kubectl", "--request-timeout=3s"]
    if context:
        args.append("--context=" + context)
    try:
        response = subprocess.run(args + ["get", "--raw=" + path], capture_output=True, timeout=5)
    except subprocess.TimeoutExpired:
        raise Invalid("api_timeout")
    except OSError:
        raise Invalid("api_unavailable")
    if response.returncode:
        error = response.stderr.lower()
        if b"forbidden" in error or b"unauthorized" in error:
            raise Invalid("access_denied")
        if b"notfound" in error or b"not found" in error:
            raise Invalid("not_found")
        if b"timeout" in error or b"deadline exceeded" in error:
            raise Invalid("api_timeout")
        if b"network is unreachable" in error or b"no route to host" in error or b"dial tcp" in error:
            raise Invalid("network_unavailable")
        raise Invalid("api_unavailable")
    return json.loads(response.stdout, object_pairs_hook=distinct)


def probe():
    namespace = get("/api/v1/namespaces/kube-system")
    require(namespace["kind"] == "Namespace" and namespace["metadata"]["name"] == "kube-system"
            and namespace["metadata"]["uid"] == cluster, "identity_changed")
    obj = get("/api/v1/nodes/" + node_name)
    meta = obj["metadata"]
    require(obj["kind"] == "Node" and meta["name"] == node_name and meta["uid"] == node and
            obj["status"]["nodeInfo"]["systemUUID"].lower() == uid, "identity_changed")
    if meta.get("deletionTimestamp") or obj["spec"].get("unschedulable"):
        return dict(status="drain")
    lease = get("/apis/coordination.k8s.io/v1/namespaces/kube-node-lease/leases/" + node_name)
    meta = lease["metadata"]
    spec = lease["spec"]
    owners = [o for o in meta["ownerReferences"] if o["kind"] == "Node"]
    require(lease["kind"] == "Lease" and lease["apiVersion"] == "coordination.k8s.io/v1"
            and meta["namespace"] == "kube-node-lease" and meta["name"] == node_name
            and not meta.get("deletionTimestamp") and spec["holderIdentity"] == node_name
            and len(owners) == 1 and owners[0]["uid"] == node and owners[0]["name"] == node_name,
            "identity_changed")
    ready, = [c for c in obj["status"]["conditions"] if c["type"] == "Ready"]
    return dict(status="ok", lease_uid=meta["uid"], renewal=spec["renewTime"],
                duration_sec=spec["leaseDurationSeconds"], ready=ready["status"],
                ready_transition=ready["lastTransitionTime"])


def validate_reading(data):
    require(uuid(data["lease_uid"]) and type(data["duration_sec"]) is int and
            0 < data["duration_sec"] <= 86400 and data["ready"] in ("True", "False", "Unknown"))
    timestamp(data["renewal"])
    timestamp(data["ready_transition"])


def publish():
    target = directory(Path(folder))
    observed = clock()
    try:
        reading = probe()
        if reading["status"] == "ok":
            validate_reading(reading)
    except (Invalid, OSError, KeyError, TypeError, AttributeError, ValueError) as error:
        reason = str(error) if isinstance(error, Invalid) else "invalid_response"
        reading = dict(status=reason if reason in errors else "invalid_response")
    # Publish failures as well. Do not keep a previous good result through
    # revoked access, a re-registration, a timeout or malformed API data.
    save(target, filename, dict(binding, observed_ms=observed, **reading))
    print("worker_provider=" + reading["status"])
    if reading["status"] in errors:
        sys.exit(1)


def renewal_lost(observed, last, data):
    return (data["ready"] != "Unknown" and last > 0 and
            observed - last >= max(int(window), data["duration_sec"]) * 1000)


def classify(data, prev):
    observed = data["observed_ms"]
    renewed = timestamp(data["renewal"])
    current = dict(binding, observed_ms=observed, renewal=data["renewal"],
                   lease_uid=data["lease_uid"], duration_sec=data["duration_sec"],
                   ready=data["ready"], ready_transition=data["ready_transition"],
                   last_advance_ms=0)
    if any(prev.get(key) != value for key, value in binding.items()):
        return "UNKNOWN", "baseline", current
    elapsed = observed - prev["observed_ms"]
    last = prev["last_advance_ms"]
    require(type(last) is int and 0 <= last <= prev["observed_ms"])
    if elapsed == 0 and all(prev[k] == v for k, v in current.items() if k != "last_advance_ms"):
        # Only veto checks within an already confirmed incident can reuse the
        # last STALE reading. This never writes a sample or advances the clock.
        if recheck_id == digest(binding, observed) and renewal_lost(observed, last, data):
            return "STALE", "stale_recheck", None
        return "UNKNOWN", "duplicate", None
    require(elapsed > 0, "out_of_order")
    if elapsed > int(max_gap) * 1000:
        return "UNKNOWN", "sample_gap", current
    if data["lease_uid"] != prev["lease_uid"] or data["duration_sec"] != prev["duration_sec"]:
        return "UNKNOWN", "lease_changed", current
    previous = timestamp(prev["renewal"])
    if renewed > previous:
        current["last_advance_ms"] = observed
        return "PROGRESS", "renewed", current
    if renewed < previous:
        return "UNKNOWN", "renewal_rollback", current
    if data["ready"] != prev["ready"] or data["ready_transition"] != prev["ready_transition"]:
        return "UNKNOWN", "ready_changed", current
    if data["ready"] == "Unknown":
        return "UNKNOWN", "ready_unknown", current
    current["last_advance_ms"] = last
    if renewal_lost(observed, last, data):
        return "STALE", "renewal_lost", current
    return "UNKNOWN", "awaiting_renewal", current


def sample():
    cache = directory(Path(state))
    key = vm + ".worker"
    sample_id = "none"
    extra = ""
    try:
        data = load(directory(Path(folder)), filename)
        require(all(data[k] == v for k, v in binding.items()), "identity_changed")
        observed = data["observed_ms"]
        require(type(observed) is int and 0 < observed <= clock(), "bad_clock")
        age = clock() - observed
        require(age <= max_age * 1000, "provider_stale")
        sample_id = digest(binding, observed)
        extra = "worker_age_ms=" + str(age)
        if data["status"] in protected:
            state_name, reason, current = "PROTECTED", data["status"], {}
        elif data["status"] in errors:
            state_name, reason, current = "UNKNOWN", data["status"], {}
        else:
            require(data["status"] == "ok")
            validate_reading(data)
            extra += " worker_ready=" + data["ready"]
            try:
                prev = load(cache, key)
            except FileNotFoundError:
                prev = {}
            state_name, reason, current = classify(data, prev)
    except (Invalid, OSError, KeyError, ValueError, TypeError, RecursionError) as error:
        reason = str(error) if isinstance(error, Invalid) else "observation_invalid"
        state_name, current = "UNKNOWN", {}
    if current is not None:
        save(cache, key, current)
    print(state_name, sample_id, "worker_reason=" + reason, extra)


require(uuid(uid) and uuid(BOOT) and uuid(cluster) and uuid(node) and
        re.fullmatch(r"[a-zA-Z0-9_.:-]+", vm) and re.fullmatch(r"[a-f0-9]{64}", version) and
        re.fullmatch(r"[a-z0-9.-]{1,253}", node_name))
max_age = min(int(max_age), int(max_gap))
require(max_age > 0 and int(window) > 0)
if operation == "publish":
    publish()
else:
    sample()
PY
}

# The caller consumes these three outputs under the per-VM operation lock.
# shellcheck disable=SC2034
hangctl_sample_worker() {
  local result
  HANGCTL_WORKER_SAMPLE_ID=none
  HANGCTL_WORKER_STATE=UNSUPPORTED
  HANGCTL_WORKER_DETAIL='worker_reason=not_required'
  [[ "${HANGCTL_WORKER_REQUIRED:-0}" == 1 ]] || return 0
  HANGCTL_WORKER_STATE=UNKNOWN
  HANGCTL_WORKER_DETAIL='worker_reason=sample_failed'
  local recheck=''
  if [[ "${HANGCTL_OBSERVATION_STATE:-}" == HANG_CONFIRMED && "${HANGCTL_SIGNAL:-}" == STOPPED &&
        -n "${HANGCTL_INCIDENT_ID:-}" && "$HANGCTL_INCIDENT_ID" == "${HANGCTL_ACTION_INCIDENT:-}" ]]; then
    recheck="${HANGCTL_WORKER_RECHECK_ID:-}"
  fi
  if result="$(hangctl__worker_eval sample "${1-}" "${2-}" "$recheck" 2>/dev/null)" && [[ -n "$result" ]]; then
    read -r HANGCTL_WORKER_STATE HANGCTL_WORKER_SAMPLE_ID HANGCTL_WORKER_DETAIL <<< "$result"
  fi
}

hangctl_publish_worker() {
  # VM IDENTITY [kubectl-context]. Run as a separate observer on the host.
  hangctl_resolve_policy "$1" "$2"
  [[ "$HANGCTL_WORKER_REQUIRED" == 1 ]] || return 1
  hangctl__worker_eval publish "$1" "$2" "${3-}" 2>/dev/null
}
