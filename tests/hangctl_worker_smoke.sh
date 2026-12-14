#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
source "$repo/lib/hangctl/policy.sh"
source "$repo/lib/hangctl/worker.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
umask 077
HANGCTL_STATE_DIR=$tmp/state
HANGCTL_WORKER_DIR=$tmp/observations
HANGCTL_POLICY_DIR=$tmp/policy
HANGCTL_CONFIRM_WINDOW_SEC=40
HANGCTL_WORKER_MAX_AGE_SEC=90
HANGCTL_SAMPLE_MAX_AGE_SEC=90
HANGCTL_DRY_RUN=0
HANGCTL_AUTO_RECOVERY_ENABLED=1
mkdir "$HANGCTL_STATE_DIR" "$HANGCTL_WORKER_DIR" "$HANGCTL_POLICY_DIR" "$tmp/bin"
export PATH="$tmp/bin:$PATH"
vm=worker-06
export vm_id=11111111-1111-1111-1111-111111111111
export node_id=22222222-2222-2222-2222-222222222222
export cluster_id=33333333-3333-3333-3333-333333333333
identity=$vm_id:1234:5678
file=$HANGCTL_WORKER_DIR/$vm_id.json
policy=$HANGCTL_POLICY_DIR/vm-$vm_id.json
# Keep synthetic timestamps positive even on freshly booted CI workers.
# The outer timeout and mocked kubectl still run with real deadlines.
timeout() {
  [[ "$4 $5 $6" == 'python3 -I -' ]] || return 1
  command timeout "$1" "$2" "$3" python3 -I -c '
import sys, time
time.monotonic_ns = lambda: 1_000_000_000_000
exec(compile(sys.stdin.read(), "worker-test", "exec"))
' "${@:7}"
}
export fixture=ok
cat > "$tmp/bin/kubectl" <<'PY'
#!/usr/bin/env python3
import json, os, sys
assert sys.argv[1:4] == ["--request-timeout=3s", "--context=test", "get"]
path = sys.argv[4]
fixture = os.environ["fixture"]
node = os.environ["node_id"]
if fixture in ("forbidden", "offline", "unavailable"):
    message = {"forbidden": "Forbidden", "offline": "dial tcp", "unavailable": "503"}[fixture]
    sys.exit(message + " never-log-credentials")
if path == "--raw=/api/v1/namespaces/kube-system":
    obj = dict(kind="Namespace", metadata=dict(name="kube-system", uid=os.environ["cluster_id"]))
elif path == "--raw=/api/v1/nodes/worker-06":
    obj = dict(kind="Node", metadata=dict(name="worker-06", uid=node),
               spec=dict(unschedulable=fixture == "drain"),
               status=dict(nodeInfo=dict(systemUUID=os.environ["vm_id"]),
                           conditions=[dict(type="Ready", status="True", lastTransitionTime="2020-01-01T00:00:00Z")]))
elif path == "--raw=/apis/coordination.k8s.io/v1/namespaces/kube-node-lease/leases/worker-06":
    obj = dict(kind="Lease", apiVersion="coordination.k8s.io/v1",
               metadata=dict(name="worker-06", namespace="kube-node-lease",
                             uid="44444444-4444-4444-4444-444444444444",
                             ownerReferences=[dict(kind="Node", name="worker-06",
                                                   uid="old-node" if fixture == "reused" else node)]),
               spec=dict(holderIdentity="worker-06", leaseDurationSeconds=20,
                         renewTime="2020-01-01T00:00:00.000001Z"))
else:
    sys.exit("unexpected request")
print(json.dumps(obj))
PY
chmod 700 "$tmp/bin/kubectl"

fail() { echo "FAIL: $* $HANGCTL_WORKER_DETAIL" >&2; exit 1; }
sample() {
  hangctl_sample_worker "$vm" "$identity"
  [[ "$HANGCTL_WORKER_STATE" == "$1" && "$HANGCTL_WORKER_DETAIL" == *"worker_reason=$2"* ]] ||
    fail "expected $1/$2 got $HANGCTL_WORKER_STATE"
}
publish() { hangctl_publish_worker "$vm" "$identity" test > "$tmp/provider"; }
update() {
  python3 -I - "$file" "$@" <<'PY'
import json, sys, os
from pathlib import Path
path = Path(sys.argv[1])
row = json.loads(path.read_text())
row["observed_ms"] = 1_000_000 - int(sys.argv[2])*1000
for arg in sys.argv[3:]:
    k, v = arg.split("=",1)
    row[k] = v
temp = path.with_suffix(".tmp")
temp.write_text(json.dumps(row))
os.replace(temp, path)
PY
}

sample UNSUPPORTED not_required
cat > "$policy" <<JSON
{
  "version":"r1", "mode":"auto", "type":"worker",
  "host_boot_id":"$(cat /proc/sys/kernel/random/boot_id)",
  "vm_uuid":"$vm_id", "identity":"$identity", "expires_at":$(($(date +%s)+1800)),
  "worker":{"cluster_uid":"$cluster_id","node_uid":"$node_id","node_name":"worker-06"}
}
JSON
hangctl_resolve_policy "$vm" "$identity"
[[ "$HANGCTL_WORKER_REQUIRED" == 1 && "$HANGCTL_EFFECTIVE_MODE" == auto ]]
sample UNKNOWN observation_invalid
publish
update 78
sample UNKNOWN baseline
update 71 renewal=2020-01-01T00:00:00.000002Z
sample PROGRESS renewed
sample_id=$HANGCTL_WORKER_SAMPLE_ID
sample UNKNOWN duplicate
[[ "$sample_id" == "$HANGCTL_WORKER_SAMPLE_ID" ]]
update 60
sample UNKNOWN awaiting_renewal
update 29
sample STALE renewal_lost
[[ "$sample_id" != "$HANGCTL_WORKER_SAMPLE_ID" ]]
sample UNKNOWN duplicate
update 20
sample STALE renewal_lost
update 19 ready=False
sample UNKNOWN ready_changed
update 18
sample UNKNOWN awaiting_renewal
update 17 renewal=2019-01-01T00:00:00Z
sample UNKNOWN renewal_rollback
update 16 lease_uid=55555555-5555-5555-5555-555555555555
sample UNKNOWN lease_changed
update 15 policy_version=obsolete
sample UNKNOWN identity_changed
publish
update 91
sample UNKNOWN provider_stale
update -300
sample UNKNOWN bad_clock
publish
update 5
sample UNKNOWN baseline
update 10
sample UNKNOWN out_of_order
publish
update 1 status=maintenance
sample PROTECTED maintenance
fixture=drain
publish
sample PROTECTED drain
sample PROTECTED drain

# Revocations and re-registration must invalidate a previously usable sample.
for pair in reused:identity_changed forbidden:access_denied offline:network_unavailable unavailable:api_unavailable; do
  fixture=${pair%:*}
  if publish; then fail "accepted $fixture"; fi
  sample UNKNOWN "${pair#*:}"
  ! grep -q never-log-credentials "$tmp/provider" "$file" || fail 'raw kubectl stderr leaked'
done
fixture=ok
for key in node_id cluster_id vm_id; do
  old=${!key}
  printf -v "$key" 99999999-9999-9999-9999-999999999999
  if publish; then fail "accepted a changed $key"; fi
  printf -v "$key" '%s' "$old"
  sample UNKNOWN identity_changed
done
publish
chmod 666 "$file"
sample UNKNOWN unsafe_file
rm "$file"
ln -s "$policy" "$file"
sample UNKNOWN observation_invalid
echo 'PASS trusted worker binding, lease renewal, API failures and drain protection'
