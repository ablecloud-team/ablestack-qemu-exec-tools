# SPDX-License-Identifier: Apache-2.0
"""Reclaim released Cloud-managed COLO overlays under the FT lifecycle lock."""

import base64
import errno
import json
import os
from pathlib import Path
import re
import shlex
import stat
import subprocess
import sys
import time
from urllib.parse import urlsplit
import uuid

from xcolo_incident import trusted_request, write_record
from xcolo_release import ReleaseError, command
from xcolo_retention import guard as guard_storage_references

LOCAL = "qemu:///system"
NAME = re.compile(r"[A-Za-z0-9_-][A-Za-z0-9_.-]{0,119}")
FILE = re.compile(r"(primary-active|secondary-(?:active|hidden))-[A-Za-z0-9_-]{1,10}\.qcow2")
TARGET = re.compile(r"[A-Za-z0-9_-]{1,10}")
TERMINAL = {"released", "superseded", "unused_rollback", "reviewed_legacy"}
BATCH_SIZE = 4


def require(condition, reason):
    if not condition:
        raise ReleaseError(reason)


def safe_name(name):
    require(isinstance(name, str) and NAME.fullmatch(name), "invalid_vm_identity")
    return name


def generation_of(vm, generation):
    require(isinstance(generation, str) and
            re.fullmatch(r"protect-" + re.escape(vm) + r"-[0-9]{14}-[0-9a-f]{8}", generation),
            "invalid_generation")
    return generation


def uuid_of(value):
    return str(uuid.UUID(value))


def host_id():
    return uuid.UUID(Path("/etc/machine-id").read_text().strip()).hex


def directory(path, create=False):
    if create:
        path.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = path.lstat()
    require(stat.S_ISDIR(info.st_mode) and path.resolve(strict=True) == path
            and info.st_uid == 0 and not info.st_mode & 0o022, "untrusted_directory")


def file_info(path):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1
            and path.resolve(strict=True) == path, "untrusted_overlay")
    return info


def identity(info):
    return [info.st_dev, info.st_ino]


def virsh(*args):
    return command("virsh", "-c", LOCAL, *args, timeout=10).strip()


def qmp(vm, operation):
    reply = json.loads(virsh("qemu-monitor-command", vm, json.dumps({"execute": operation})))
    require("return" in reply, "unverifiable_qmp_" + operation)
    return reply["return"]


def verify_domain(name, expected):
    require(uuid_of(virsh("domuuid", name)) == expected, "domain_identity_changed")


class Peer:
    def __init__(self, uri, binary, vm):
        endpoint = urlsplit(uri)
        require(endpoint.scheme == "qemu+ssh" and endpoint.path == "/system" and not endpoint.query
                and not endpoint.fragment and not endpoint.password and endpoint.hostname
                and re.fullmatch(r"[A-Za-z0-9_.:-]+", endpoint.hostname), "invalid_peer_uri")
        user = endpoint.username or "root"
        require(re.fullmatch(r"[A-Za-z0-9_-]+", user), "invalid_peer_user")
        self.argv = ["ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                     "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=5"]
        if endpoint.port:
            self.argv.extend(["-p", str(endpoint.port)])
        self.argv.extend(["--", user + "@" + endpoint.hostname])
        self.binary = binary
        self.vm = vm

    def call(self, operation, payload):
        request = base64.urlsafe_b64encode(json.dumps(payload).encode()).decode()
        remote = shlex.join([self.binary, "overlay-gc-peer", "--vm", self.vm,
                             "--operation", operation, "--operation-intent", request, "--json"])
        reply = subprocess.run([*self.argv, remote], capture_output=True, text=True, timeout=55)
        try:
            result = json.loads(reply.stdout)
        except json.JSONDecodeError:
            raise ReleaseError(reply.stderr.strip() or "peer_unreachable") from None
        require(reply.returncode == 0 and result.get("result") == "ok",
                result.get("reason", "peer_check_failed"))
        return result


class Store:
    def __init__(self, root, xml, state, vm):
        self.vm = safe_name(vm)
        self.root = Path(root) / vm / "xcolo"
        self.xml = Path(xml)
        self.state = Path(state)
        self.records = self.xml.parent / "overlay-retirement" / vm

    def record_path(self, generation):
        return self.records / (generation_of(self.vm, generation) + ".json")

    def read(self, generation):
        path = self.record_path(generation)
        try:
            path.lstat()
        except FileNotFoundError:
            return {}
        directory(self.records)
        record = trusted_request(path)
        require(record["vm"] == self.vm and record["generation"] == generation
                and record["host"] == host_id(), "ownership_record_mismatch")
        return record

    def save(self, record):
        directory(self.records, create=True)
        write_record(self.record_path(record["generation"]), record)

    def begin(self, context, role):
        generation = generation_of(self.vm, context["generation"])
        pair = {
            "vm": self.vm, "source_uuid": uuid_of(context["source_uuid"]),
            "standby": safe_name(context["standby"]), "standby_uuid": uuid_of(context["standby_uuid"]),
            "generation": generation, "host": host_id(), "role": role,
            "other_host": uuid.UUID(context["other_host"]).hex,
        }
        require(pair["host"] != pair["other_host"], "same_host_pair")
        if role == "primary":
            pair["peer_uri"] = context["peer_uri"]
        prefixes = ("primary-active",) if role == "primary" else ("secondary-active", "secondary-hidden")
        targets = context.get("targets", [])
        require(targets and all(TARGET.fullmatch(target) for target in targets)
                and len(set(targets)) == len(targets), "invalid_disk_targets")
        pair["expected"] = sorted(f"{prefix}-{target}.qcow2" for prefix in prefixes for target in targets)
        stored = self.read(generation)
        if stored:
            require(all(stored.get(k) == v for k, v in pair.items())
                    and not stored.get("retired"), "generation_not_reusable")
            return stored
        record = dict(pair, members={}, exposed=False, terminal=None, retired=False, completed=False,
                      deletion_intent={}, deleted={})
        self.save(record)
        return record

    def candidates(self, generation, role):
        folder = self.root / generation_of(self.vm, generation)
        if not folder.exists() and not folder.is_symlink():
            return {}
        directory(folder)
        members = {}
        for path in sorted(folder.iterdir()):
            match = FILE.fullmatch(path.name)
            if match and match[1].startswith(role):
                members[path.name] = file_info(path)
        return members

    def claim(self, generation, expected=None):
        record = self.read(generation)
        require(record and not record["retired"], "generation_not_reusable")
        observed = self.candidates(generation, record["role"])
        require(set(observed).issubset(record["expected"]), "unregistered_overlay_member")
        if expected is not None:
            require(set(observed) == set(expected) and observed, "legacy_inventory_changed")
        for name, info in observed.items():
            previous = record["members"].setdefault(name, identity(info))
            require(previous == identity(info), "overlay_identity_changed")
        self.save(record)
        return record

    def mark(self, generation, reason):
        record = self.read(generation)
        if record and reason == "exposed":
            record["exposed"] = True
        elif record and reason in TERMINAL:
            if reason == "unused_rollback" and record["exposed"]:
                return
            record["terminal"] = reason
        if record:
            self.save(record)

    def runtime_state(self):
        filename = self.state / (self.vm + ".state")
        if not filename.exists():
            return {}
        return {key: value.strip("'\"") for line in filename.read_text().splitlines()
                if "=" in line for key, value in [line.split("=", 1)]}

    def check_plan_refs(self, generation):
        state = self.runtime_state()
        require(state.get("protect_job_state") not in {"accepted", "running"}
                and state.get("xcolo_runtime_recovery_required") != "true"
                and state.get("xcolo_overlay_generation") != generation
                and (state.get("xcolo_failback_from_generation") != generation
                     or state.get("xcolo_failback_stage") == "complete"),
                "generation_still_needed")
        return state

    def inspect(self, generation, role, names=None):
        self.check_plan_refs(generation)
        entries = self.candidates(generation, role)
        selected = set(entries) if names is None else set(names)
        require(set(entries).issubset(selected), "unregistered_overlay_member")
        files = {self.root / generation / name: info for name, info in entries.items()}
        if files:
            check_references(self, generation, files)
        return entries

    def verified_members(self, record):
        require(record["members"], "empty_ownership_manifest")
        files = self.inspect(record["generation"], record["role"], record["members"])
        for name, info in files.items():
            require(record["members"][name] == identity(info), "overlay_identity_changed")
        return files

    def retire(self, record):
        self.verified_members(record)
        record["retired"] = True
        self.save(record)

    def prune(self, record):
        require(record["retired"], "retirement_not_committed")
        if not record["completed"]:
            files = self.verified_members(record)
            intent = record["deletion_intent"]
            deleted = record["deleted"]
            for name in intent.keys() - files.keys():
                deleted[name] = intent[name]
            if files:
                folder = self.root / record["generation"]
                descriptor = os.open(folder, os.O_DIRECTORY | os.O_NOFOLLOW)
                try:
                    for name, before in files.items():
                        after = os.stat(name, dir_fd=descriptor, follow_symlinks=False)
                        require(identity(after) == identity(before) and after.st_nlink == 1
                                and stat.S_ISREG(after.st_mode) and name not in deleted, "overlay_identity_changed")
                        intent[name] = after.st_blocks * 512
                        self.save(record)
                        os.unlink(name, dir_fd=descriptor)
                        os.fsync(descriptor)
                        deleted[name] = intent[name]
                        self.save(record)
                finally:
                    os.close(descriptor)
            try:
                (self.root / record["generation"]).rmdir()
            except FileNotFoundError:
                pass
            except OSError as error:
                if error.errno != errno.ENOTEMPTY:
                    raise
            record["completed"] = True
            self.save(record)
        return dict(reclaimed_bytes=sum(record["deleted"].values()), files=len(record["deleted"]))

    def inventory(self):
        result = []
        if self.root.is_dir():
            for folder in sorted(self.root.iterdir()):
                try:
                    generation_of(self.vm, folder.name)
                except ReleaseError:
                    continue
                record = self.read(folder.name)
                result.append({"generation": folder.name, "terminal": record.get("terminal"),
                               "owned": bool(record), "retired": record.get("retired", False),
                               "files": sorted(set(self.candidates(folder.name, "primary"))
                                               | set(self.candidates(folder.name, "secondary")))})
        return result


def image_chain(path, files):
    images = json.loads(command("qemu-img", "info", "-U", "--backing-chain", "--output=json", path, timeout=8))
    for image in images:
        name = image.get("filename", "")
        if not name.startswith("/") and not re.match(r"[a-z]+:", name):
            name = str(Path(path).parent / name)
        check_path(name, files)


def check_path(name, files):
    if not name.startswith("/"):
        return
    path = Path(name)
    require(path.resolve() not in files, "referenced_by_backing_chain")
    try:
        require(identity(path.stat()) not in files.values(), "referenced_by_backing_chain")
    except FileNotFoundError:
        pass


def check_references(store, generation, candidates):
    prefix = str(store.root / generation) + "/"
    files = {path: identity(info) for path, info in candidates.items()}
    guard_storage_references(list(files), [], extra_dirs=(store.root,))
    for path in (store.xml / store.vm, store.xml.parent / "planned-snapshots", store.xml.parent / "failback-retention"):
        if not path.is_dir():
            continue
        for entry in path.rglob("*"):
            if entry.suffix not in {".json", ".xml"} or not entry.is_file():
                continue
            data = entry.read_text()
            require(prefix not in data, "referenced_by_recovery_metadata")
            if path.name == "failback-retention" and entry.suffix == ".json":
                receipt = json.loads(data)
                require(receipt.get("generation") != generation
                        or not (receipt.get("pinned") or receipt.get("state") == "pending"),
                        "referenced_by_pending_recovery")
                for disk in receipt.get("disks", {}).values():
                    image = disk.get("path")
                    if receipt.get("generation") == generation and image and Path(image).exists():
                        image_chain(image, files)
    for entry in store.state.glob(store.vm + ".state*"):
        if entry.is_file():
            require(prefix not in entry.read_text(), "referenced_by_live_plan")


def check_pair(record, request):
    require(record and record["generation"] == request["generation"]
            and record["source_uuid"] == request["source_uuid"]
            and record["standby_uuid"] == request["standby_uuid"]
            and record["other_host"] == request["host"]
            and record["host"] == request["other_host"], "peer_ownership_mismatch")


def peer_action(store, operation, request):
    if operation == "identify":
        return {"host": host_id()}
    if operation == "list":
        return {"host": host_id(), "items": store.inventory()}
    generation = generation_of(store.vm, request["generation"])
    if operation == "begin":
        # The Cloud standby can still have its pre-COLO UUID or no definition.
        # The generated runtime identity is carried by the source ownership record.
        record = store.begin(request, "secondary")
        return {"host": record["host"]}
    if operation == "legacy-check":
        verify_domain(request["standby"], request["standby_uuid"])
        require(qmp(request["standby"], "query-colo-status")["mode"] == "secondary", "standby_not_mirroring")
        files = store.inspect(generation, "secondary", request["files"])
        require(set(files) == set(request["files"]) and files, "legacy_inventory_changed")
        return {"host": host_id(), "files": sorted(files)}
    if operation == "legacy-begin":
        peer_action(store, "legacy-check", request)
        store.begin(request, "secondary")
        store.claim(generation, request["files"])
        return {"host": host_id()}
    record = store.read(generation)
    check_pair(record, request)
    if operation == "claim":
        store.claim(generation)
        return {}
    if operation == "retire":
        store.retire(record)
        return {}
    if operation == "prune":
        return store.prune(record)
    raise ReleaseError("unknown_peer_operation")


def pair_payload(record):
    return {key: record[key] for key in
            ("generation", "host", "other_host", "source_uuid", "standby", "standby_uuid")}


def verified_legacy(store, binary, request, uri):
    generation = generation_of(store.vm, request["generation"])
    require(request["vm"] == store.vm and isinstance(request.get("evidence"), str)
            and len(request["evidence"].strip()) >= 20, "missing_legacy_evidence")
    state = store.check_plan_refs(generation)
    require(state.get("protection_state") == "colo_running" and state.get("transport_state") == "mirroring"
            and state.get("active_side") == "primary" and state.get("fencing_state") in {"clear", "cleared"}
            and state.get("secondary_vm_name") == request["standby"]
            and qmp(store.vm, "query-colo-status")["mode"] == "primary", "primary_not_mirroring")
    verify_domain(store.vm, request["source_uuid"])
    files = store.inspect(generation, "primary", request["primary_files"])
    targets = [name.removeprefix("primary-active-").removesuffix(".qcow2") for name in files]
    require(set(request["secondary_files"]) ==
            {f"secondary-{kind}-{target}.qcow2" for target in targets for kind in ("active", "hidden")},
            "legacy_disk_pair_mismatch")
    require(set(files) == set(request["primary_files"]) and files, "legacy_inventory_changed")
    peer = Peer(uri, binary, store.vm)
    context = dict(request, peer_uri=uri, host=host_id(), other_host=host_id(), files=request["secondary_files"], targets=targets)
    response = peer.call("legacy-check", context)
    return peer, context, response["host"], files


def reconcile(store, binary):
    results = []
    if not store.records.is_dir():
        return results
    pending = [store.read(path.stem) for path in sorted(store.records.glob("*.json"))]
    pending = [record for record in pending if record.get("role") == "primary"
               and record.get("terminal") and not record.get("pair_completed")]
    for record in sorted(pending, key=lambda entry: entry.get("last_attempt_ns", 0))[:BATCH_SIZE]:
        record["last_attempt_ns"] = time.time_ns()
        store.save(record)
        generation = record["generation"]
        try:
            peer = Peer(record["peer_uri"], binary, store.vm)
            payload = pair_payload(record)
            store.verified_members(record)
            peer.call("retire", payload)
            store.retire(record)
            remote = peer.call("prune", payload)
            local = store.prune(record)
            record["pair_completed"] = True
            store.save(record)
            results.append({"generation": generation, "result": "reclaimed",
                            "primary": local, "secondary": {k: remote[k] for k in ("files", "reclaimed_bytes")}})
        except (ReleaseError, ValueError, TypeError, KeyError, OSError, subprocess.SubprocessError) as error:
            results.append({"generation": generation, "result": "deferred", "reason": str(error)})
    return results


def main(argv):
    root, xml, state, binary, vm, operation, argument, uri = argv
    if operation == "queued-vms":
        ledger = Path(xml).parent / "overlay-retirement"
        queue = {}
        for path in ledger.glob("*/*.json"):
            record = trusted_request(path)
            if (record.get("role") == "primary" and record.get("terminal") and not record.get("pair_completed")
                    and NAME.fullmatch(path.parent.name)):
                last = record.get("last_attempt_ns", 0)
                queue[path.parent.name] = min(queue.get(path.parent.name, last), last)
        return {"vms": sorted(queue, key=queue.__getitem__)}
    store = Store(root, xml, state, vm)
    if operation.startswith("peer:"):
        return peer_action(store, operation.removeprefix("peer:"), json.loads(base64.urlsafe_b64decode(argument)))
    if operation == "list":
        result = {"local": store.inventory()}
        if uri:
            result["secondary"] = Peer(uri, binary, vm).call("list", {})["items"]
        return result
    if operation in {"check-legacy", "adopt-legacy"}:
        request = trusted_request(argument)
        peer, context, standby_host, files = verified_legacy(store, binary, request, uri)
        if operation == "adopt-legacy":
            peer.call("legacy-begin", context)
            own = store.begin(dict(context, other_host=standby_host), "primary")
            own["review_evidence"] = request["evidence"]
            store.save(own)
            store.claim(own["generation"], request["primary_files"])
            store.mark(own["generation"], "reviewed_legacy")
        return {"generation": context["generation"], "primary": sorted(files), "secondary": context["files"]}
    if operation == "begin":
        context = json.loads(argument)
        peer = Peer(uri, binary, vm)
        host = peer.call("identify", context)["host"]
        record = store.begin(dict(context, other_host=host, peer_uri=uri), "primary")
        peer.call("begin", dict(context, other_host=record["host"]))
        return {}
    if operation == "claim":
        if store.read(argument):
            record = store.claim(argument)
            Peer(record["peer_uri"], binary, vm).call("claim", pair_payload(record))
        return {}
    if operation == "reconcile":
        return {"items": reconcile(store, binary)}
    if operation in TERMINAL | {"exposed"}:
        store.mark(argument, operation)
        return {}
    if operation == "check-reuse":
        try:
            generation_of(vm, argument)
        except ReleaseError:
            return {}  # Older generation names are outside this collector's ownership.
        require(not store.read(argument).get("retired"), "generation_not_reusable")
        return {}
    raise ReleaseError("unknown_overlay_operation")


if __name__ == "__main__":
    try:
        print(json.dumps(dict(main(sys.argv[1:]), result="ok")))
    except (ReleaseError, ValueError, TypeError, KeyError, OSError, subprocess.SubprocessError) as exc:
        print(json.dumps({"result": "deferred", "reason": str(exc)}))
        sys.exit(1)
