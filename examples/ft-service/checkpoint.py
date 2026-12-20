"""Apply one measured FT interval to an existing, healthy primary (root, Linux)."""
import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
from uuid import UUID


def replace(path, value):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        name = tmp.name
        try:
            tmp.write(value)
            tmp.flush()
            os.fsync(tmp.fileno())
            os.replace(name, path)
        finally:
            Path(name).unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("domain")
    parser.add_argument("uuid", type=UUID)
    parser.add_argument("milliseconds", type=int)
    parser.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    vm, delay = args.domain, args.milliseconds
    if not re.fullmatch(r"i-\d+-\d+-VM", vm) or not 1 <= delay <= 60000:
        parser.error("expected a Mold user VM and a delay in 1..60000 ms")

    def virsh(cmd, *params):
        return subprocess.check_output(["virsh", cmd, vm, *params],
                                       text=True, timeout=10).strip()

    def qmp(command, **values):
        request = json.dumps({"execute": command, "arguments": values})
        return json.loads(virsh("qemu-monitor-command", request))["return"]

    def current():
        return qmp("query-migrate-parameters")["x-checkpoint-delay"]

    def set_live(ms):
        qmp("migrate-set-parameters", **{"x-checkpoint-delay": ms})
        if current() != ms:
            raise RuntimeError("QMP readback mismatch")

    root = Path("/run/ablestack-vm-ftctl")
    profile = Path("/etc/ablestack/ftctl.d") / (vm + ".conf")
    policy = Path("/etc/ablestack/ftctl-checkpoint.d") / (vm + ".ms")
    with (root / "locks" / (vm + ".lock")).open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        state = dict(line.split("=", 1) for line in
                     (root / "state" / (vm + ".state")).read_text().splitlines() if "=" in line)
        required = dict(active_side="primary", protection_state="colo_running",
                        transport_state="mirroring", fencing_state="clear",
                        xcolo_steady_state_gate="ok", xcolo_primary_guest_health_gate="ok")
        if not required.items() <= state.items() or UUID(virsh("domuuid")) != args.uuid:
            raise RuntimeError("VM identity or FT state mismatch")
        if qmp("query-colo-status")["mode"] != "primary" or qmp("query-migrate")["status"] != "colo":
            raise RuntimeError("no live COLO primary")
        if any(p.is_symlink() or not p.is_file() for p in (policy, profile)):
            raise RuntimeError("expected regular profile and explicit per-VM policy")
        old, saved, live = profile.read_bytes(), policy.read_bytes(), current()
        key = b'FTCTL_PROFILE_XCOLO_CHECKPOINT_DELAY='
        expected = key + b'"%d"' % live
        if (old.count(key) != 1 or old.splitlines().count(expected) != 1 or int(saved) != live or
                b'FTCTL_PROFILE_MODE="ft"' not in old.splitlines() or
                b'FTCTL_PROFILE_NAME="' + str(args.uuid).encode() + b'"' not in old.splitlines()):
            raise RuntimeError("policy/profile/live drift")
        print(vm, live, "->", delay, "ms", "apply" if args.apply else "dry-run")
        if not args.apply or live == delay:
            return
        try:
            set_live(delay)
            replace(policy, b"%d\n" % delay)
            replace(profile, old.replace(expected + b'\n', key + b'"%d"\n' % delay))
            if current() != delay or int(policy.read_bytes()) != delay or key + b'"%d"' % delay not in profile.read_bytes().splitlines():
                raise RuntimeError("persisted delay mismatch")
        except BaseException:
            try:
                replace(profile, old)
            finally:
                try:
                    replace(policy, saved)
                finally:
                    set_live(live)
            raise


if __name__ == "__main__":
    main()
