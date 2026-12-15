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
"""Observe a cloud-managed FT source and retain its crash fence across reboots."""

import argparse
import fcntl
import json
import logging
import os
from pathlib import Path
from xml.etree import ElementTree as ET
import re
import subprocess
import sys
import tempfile
import time
import uuid


STATE = Path("/var/lib/ablestack-vm-ftctl/incidents")
HOOK = Path("/etc/libvirt/hooks/qemu.d/50-ablestack-ftctl-incident")
BOOT_ID = Path("/proc/sys/kernel/random/boot_id")
VM_NAME = re.compile(r"[A-Za-z0-9_.-]{1,120}\Z")
GENERATION = re.compile(r"[A-Za-z0-9_.-]{1,170}\Z")
PLAN_ACTIONS = {"stop", "switchover", "maintenance", "relocate"}
PLAN_TERMINAL = {"completed", "aborted", "interrupted"}
PLAN_LEASE = 900


def state_path(vm):
    if not VM_NAME.fullmatch(vm) or vm in {".", ".."}:
        raise ValueError("invalid domain name")
    return STATE / f"{vm}.json"


def read_record(path):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return {}


def remove_arm(vm):
    path = state_path(vm)
    if not path.exists():
        return
    with (STATE / f"{vm}.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if not read_record(path).get("fenced"):
            path.unlink(missing_ok=True)


def write_record(path, record):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as stream:
        try:
            json.dump(record, stream)
            stream.flush()
            os.fsync(stream.fileno())
            os.replace(stream.name, path)
            descriptor = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(descriptor)
            finally:
                os.close(descriptor)
        finally:
            Path(stream.name).unlink(missing_ok=True)


def cutback(action, vm, generation):
    path = state_path(vm)
    if not path.exists():
        return
    with (STATE / f"{vm}.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        state = read_record(path)
        if not state.get("fenced"):
            return
        if state["generation"] != generation:
            raise ValueError("cutback generation does not own the VM fence")
        if action == "complete-cutback":
            path.unlink()
        elif action == "allow-cutback":
            state.update(cutback_boot=boot_id(), cutback_until=int(time.time()) + 40, cutback_started=False)
            write_record(path, state)
        else:
            for key in ("cutback_boot", "cutback_until", "cutback_started"):
                state.pop(key, None)
            write_record(path, state)


def boot_id():
    return BOOT_ID.read_text().strip()


def hook(vm, operation, phase, reason):
    if not VM_NAME.fullmatch(vm) or vm in {".", ".."}:
        return 0
    path = state_path(vm)
    # An unregistered guest needs neither privileged state writes nor policy checks.
    if not path.exists():
        return 0
    with (STATE / f"{vm}.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        state = read_record(path)
        if not state:
            return 0
        if state.get("fenced") and (operation, phase) in {
            ("prepare", "begin"), ("start", "begin"), ("migrate", "begin"),
            ("restore", "begin"), ("attach", "begin"),
        }:
            permit = (operation in {"prepare", "start"} and not state.get("cutback_started") and
                      state.get("cutback_boot") == boot_id() and state.get("cutback_until", 0) >= time.time())
            if not permit:
                logging.error("FT source %s is fenced for %s", vm, state["generation"])
                return 1
        plan = state.get("plan")
        if plan and plan["phase"] == "stopped" and not state.get("fenced") and (
                (operation, phase) in {("prepare", "begin"), ("start", "begin"), ("restore", "begin"),
                                       ("migrate", "begin"), ("attach", "begin")}):
            plan["phase"] = "interrupted"
            write_record(path, state)
        if (operation, phase) == ("started", "begin") and state.get("cutback_until"):
            state["cutback_started"] = True
            write_record(path, state)
        if (operation, phase) == ("release", "end") and not state.get("fenced"):
            state["stop_reason"] = reason if reason != "-" else "unknown"
            state["stopped_at"] = int(time.time())
            if reason == "crashed" and state["boot_id"] == boot_id():
                xml = ET.parse(sys.stdin).getroot()
                if xml.findtext("uuid") == state["vm_uuid"]:
                    state["fenced"] = True
                    state["fence_id"] = str(uuid.uuid4())
            elif plan and plan["phase"] == "prepared" and reason in {"shutdown", "destroyed"} \
                    and plan["boot_id"] == boot_id() and state["stopped_at"] <= plan["expires_at"]:
                xml = ET.parse(sys.stdin).getroot()
                if xml.findtext("uuid") == state["vm_uuid"]:
                    plan["phase"] = "stopped"
                    plan["stop_reason"] = reason
            write_record(path, state)
    return 0


def virsh(*args, timeout=3):
    try:
        return subprocess.run(
            ["virsh", "-c", "qemu:///system", *args], capture_output=True, text=True,
            env={**os.environ, "LC_ALL": "C"}, timeout=timeout, check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None


def succeeded(result):
    return result is not None and result.returncode == 0


def qmp(vm, name):
    result = virsh("qemu-monitor-command", vm, json.dumps({"execute": name}))
    if succeeded(result):
        try:
            return json.loads(result.stdout).get("return", {})
        except ValueError:
            pass
    return {}


def trusted_request(path):
    record = Path(path)
    stat = record.lstat()
    if os.geteuid() != 0 or record.is_symlink() or not record.is_file() or stat.st_uid != 0 or stat.st_mode & 0o077:
        raise ValueError("untrusted incident request")
    return read_record(record)


def request_data(path, vm):
    return request_identity(trusted_request(path), vm)


def request_identity(request, vm):
    generation = request["generation"]
    if not GENERATION.fullmatch(generation) or not generation.startswith(f"protect-{vm}-"):
        raise ValueError("invalid protection generation")
    return {
        "generation": generation,
        "vm_uuid": str(uuid.UUID(request["source_vm_uuid"])),
        "host_uuid": str(uuid.UUID(request["source_host_uuid"])),
    }


def guest_signal(vm):
    xml = virsh("dumpxml", vm)
    if not succeeded(xml):
        return "unknown"
    if "org.qemu.guest_agent.0" not in xml.stdout:
        return "not_configured"
    reply = virsh("qemu-agent-command", vm, '{"execute":"guest-ping"}', "--timeout", "2")
    return "responsive" if succeeded(reply) else "unresponsive"


def fence_evidence(vm, identity, recorded):
    return {
        "state": "vm_stopped_fenced", "method": "libvirt_hook",
        "source_host_uuid": identity["host_uuid"], "source_vm_uuid": identity["vm_uuid"],
        "source_vm": vm, "generation": identity["generation"], "boot_id": recorded["boot_id"],
        "fence_id": recorded["fence_id"], "observed_at": int(time.time()),
        "stopped_at": recorded["stopped_at"],
    }


def observe(vm, request):
    path = state_path(vm)
    identity = request_data(request, vm)
    result = {"result": "ok", "vm": vm, "generation": identity["generation"],
              "host_capable": os.access(HOOK, os.X_OK), "guest": "unmeasured"}
    if not result["host_capable"]:
        return {**result, "fault": "vm_fencing_unsupported"}
    STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (STATE / f"{vm}.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        recorded = read_record(path)

    # Never hold a lock across virsh. The libvirt hook also takes this lock.
    active = virsh("list", "--uuid")
    if not succeeded(active):
        return {**result, "fault": "vm_state_unavailable"}
    running = identity["vm_uuid"] in active.stdout.split()
    if recorded.get("fenced"):
        if any(recorded.get(key) != value for key, value in identity.items()) or running:
            return {**result, "fault": "vm_fence_conflict"}
        # A release hook from this boot attests process termination and prevents all later starts.
        if recorded["boot_id"] != boot_id():
            return {**result, "fault": "vm_fence_previous_boot"}
        if recorded.get("manual_secondary"):
            return {**result, "fault": "expected_stop", "stop_reason": "manual_stop_verified"}
        plan = recorded.get("plan")
        planned = plan and plan.get("fence_id") == recorded["fence_id"]
        return {
            **result, "fault": "planned_stop_fenced" if planned else "qemu_crashed",
            "fence": fence_evidence(vm, identity, recorded),
        }

    if not running:
        reason = recorded.get("stop_reason", "unknown")
        expected = {"shutdown", "destroyed", "migrated", "saved", "from snapshot"}
        return {**result, "fault": "expected_stop" if reason in expected else "vm_stop_unconfirmed",
                "stop_reason": reason}

    domain = virsh("domuuid", vm)
    if not succeeded(domain) or domain.stdout.strip() != identity["vm_uuid"]:
        return {**result, "fault": "vm_identity_unconfirmed"}
    status = qmp(vm, "query-status").get("status", "unknown")
    colo = qmp(vm, "query-colo-status").get("mode", "unknown")
    if colo == "primary" and status in {"running", "colo"}:
        current = {**identity, "boot_id": boot_id()}
        with (STATE / f"{vm}.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            latest = read_record(path)
            # If the source exited during this query its hook owns the newer outcome.
            if not latest.get("fenced") and latest == recorded:
                if "plan" in latest and all(latest.get(key) == value for key, value in current.items()):
                    current["plan"] = latest["plan"]
                if latest != current:
                    write_record(path, current)
    guest = guest_signal(vm) if status in {"running", "colo"} else "unmeasured"
    if status == "guest-panicked":
        fault = "guest_panicked"
    else:
        fault = "guest_unresponsive" if guest == "unresponsive" else "none"
    return {**result, "fault": fault, "guest": guest, "qmp_state": status, "colo_role": colo}


def reset_guest(vm, request):
    identity = request_data(request, vm)
    observed = observe(vm, request)
    if observed.get("fault") not in {"guest_panicked", "guest_unresponsive"} or observed.get("colo_role") != "primary":
        return {"result": "rejected", "reason": "guest_fault_or_primary_unconfirmed"}
    with (STATE / f"{vm}.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        record = read_record(state_path(vm))
        if not record or record.get("fenced") or any(record.get(key) != value for key, value in identity.items()):
            return {"result": "rejected", "reason": "source_generation_unconfirmed"}
    # Scope reset to the verified active domain, preserving its existing block graph.
    reset = virsh("qemu-monitor-command", identity["vm_uuid"], '{"execute":"system_reset"}', timeout=10)
    if not succeeded(reset) or "error" in json.loads(reset.stdout):
        return {"result": "rejected", "reason": "guest_reset_unconfirmed"}
    return {"result": "ok", "reason": "guest_reset_accepted"}


def plan_request(vm, path):
    request = trusted_request(path)
    identity = request_identity(request, vm)
    action = request["operation"]
    if action not in PLAN_ACTIONS:
        raise ValueError("invalid planned operation")
    target_host = str(uuid.UUID(request["target_host_uuid"]))
    if target_host == identity["host_uuid"]:
        raise ValueError("planned peer must be on another host")
    plan = {
        "operation_id": str(uuid.UUID(request["operation_id"])),
        "operation": action,
        "target_host_uuid": target_host,
        "target_vm_uuid": str(uuid.UUID(request["target_vm_uuid"])),
    }
    return identity, plan


def plan_response(vm, identity, state):
    plan = dict(state["plan"])
    if plan["phase"] not in PLAN_TERMINAL and "fence_id" not in plan:
        if plan["boot_id"] != boot_id() or plan["expires_at"] < time.time():
            plan["phase"] = "expired"
    response = {"result": "ok", "version": 1, "vm": vm, "generation": identity["generation"], "plan": plan}
    if state.get("fenced") and state.get("fence_id") == plan.get("fence_id") and state["boot_id"] == boot_id():
        response["fence"] = fence_evidence(vm, identity, state)
    return response


def planned_operation(action, vm, request):
    identity, requested = plan_request(vm, request)
    path = state_path(vm)
    if not path.is_file():
        raise ValueError("source FT protection generation is not armed")
    if action == "plan-fence":
        active = virsh("list", "--uuid")
        if not succeeded(active) or identity["vm_uuid"] in active.stdout.split():
            raise ValueError("planned source stop is not confirmed")
    if action == "plan-begin":
        # The existing observe path validates the domain and refreshes its arm.
        observation = observe(vm, request)
    with (STATE / f"{vm}.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        state = read_record(path)
        if any(state.get(key) != value for key, value in identity.items()):
            raise ValueError("planned request does not match the source protection generation")
        plan = state.get("plan")
        if action == "plan-begin" and (not plan or plan["operation_id"] != requested["operation_id"]):
            if (state.get("fenced") or observation.get("colo_role") != "primary"
                    or observation.get("qmp_state") not in {"running", "colo"}):
                raise ValueError("planned operation requires an unfenced active COLO source")
            if plan and plan["phase"] not in PLAN_TERMINAL:
                raise ValueError("another planned operation must be finished or aborted")
            state["plan"] = {**requested, "phase": "prepared", "boot_id": boot_id(),
                             "expires_at": int(time.time()) + PLAN_LEASE}
            write_record(path, state)
            return plan_response(vm, identity, state)
        if not plan or any(plan.get(key) != value for key, value in requested.items()):
            raise ValueError("planned operation identity does not match")
        phase = plan["phase"]
        if action == "plan-begin" or action == "plan-status":
            return plan_response(vm, identity, state)
        if action == "plan-abort":
            if phase == "aborted":
                return plan_response(vm, identity, state)
            if state.get("fenced") or phase == "completed":
                raise ValueError("aborting cannot clear the confirmed fence or completed work")
            plan["phase"] = "aborted"
        elif action == "plan-fence":
            if plan.get("fence_id") and plan.get("fence_id") == state.get("fence_id"):
                return plan_response(vm, identity, state)
            if (state.get("fenced") or phase != "stopped" or plan["operation"] != "switchover"
                    or plan["boot_id"] != boot_id() or plan["expires_at"] < time.time()):
                raise ValueError("planned stop evidence does not authorize fencing")
            fence_id = str(uuid.uuid4())
            state.update(fenced=True, fence_id=fence_id)
            plan.update(phase="fenced", fence_id=fence_id)
        elif action == "plan-complete":
            if phase == "completed":
                return plan_response(vm, identity, state)
            expected_phase = "fenced" if plan["operation"] == "switchover" else "stopped"
            if phase != expected_phase or plan["boot_id"] != boot_id():
                raise ValueError("planned operation has no verified completion evidence")
            plan["phase"] = "completed"
        write_record(path, state)
        return plan_response(vm, identity, state)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["observe", "reset-guest", "remove-arm", "hook", "allow-cutback",
                                           "revoke-cutback", "complete-cutback", "plan-begin", "plan-status",
                                           "plan-fence", "plan-abort", "plan-complete"])
    parser.add_argument("vm")
    parser.add_argument("args", nargs="*")
    args = parser.parse_args()
    try:
        if args.action == "hook":
            return hook(args.vm, *args.args)
        if args.action == "remove-arm":
            remove_arm(args.vm)
            return 0
        if args.action in {"allow-cutback", "revoke-cutback", "complete-cutback"}:
            cutback(args.action, args.vm, *args.args)
            return 0
        if args.action.startswith("plan-"):
            print(json.dumps(planned_operation(args.action, args.vm, *args.args)))
            return 0
        action = reset_guest if args.action == "reset-guest" else observe
        print(json.dumps(action(args.vm, *args.args)))
        return 0
    except (OSError, ValueError, KeyError, TypeError, ET.ParseError) as error:
        logging.error("FT incident %s: %s", args.vm, error)
        return 1


if __name__ == "__main__":
    sys.exit(main())

