#!/usr/bin/env python3
"""Durable, host-local export fencing. Caller holds the plan transition flock."""
import json
import hashlib
import re
import stat
import socket
import subprocess
import os
import sys
from pathlib import Path


def gate(root, operation, profile):
    path = Path(root) / "ownership.json"
    current = json.loads(path.read_text()) if path.exists() else {}
    request = json.loads(Path(profile).read_text()).get("request", {}) if profile and Path(profile).is_file() else {}
    generation = request.get("exportGeneration")
    document = json.loads(Path(profile).read_text()) if profile and Path(profile).is_file() else {}
    fingerprint = hashlib.sha256(json.dumps(document.get("mapping", {}).get("disks", []), sort_keys=True).encode()).hexdigest()
    previous = int(current.get("generation", 0))
    scope = request.get("exportAuthorityScope")
    direction = request.get("exportDirection")
    if scope is not None and (not isinstance(scope, str) or not scope or direction not in ("FORWARD", "REVERSE")):
        raise ValueError("DR_EXPORT_INVALID_SCOPE")
    release_scope = request.get("releaseExportAuthorityScope")
    if release_scope is not None:
        if (operation != "STOP" or request.get("actionIntent") != "RELEASE" or scope is not None
                or release_scope != Path(root).name or current.get("scope") not in (None, release_scope)):
            raise ValueError("DR_EXPORT_SCOPE_MISMATCH")
        # A Plan release drains both directions even when both sites use this
        # worker. Keep any existing reverse scope in the stopped receipt.
        scope = current.get("scope")
        direction = current.get("direction")
    forward_scope = request.get("forwardExportAuthorityScope")
    if forward_scope is not None:
        if (operation != "STOP" or scope is not None or release_scope is not None
                or forward_scope != Path(root).name or generation is None):
            raise ValueError("DR_EXPORT_SCOPE_MISMATCH")
        if current.get("scope") and (current["scope"] != forward_scope
                or current.get("direction") != "REVERSE" or current.get("operation") != "STOP"
                or generation == previous):
            raise ValueError("DR_EXPORT_SCOPE_MISMATCH")
    elif current.get("scope") and scope != current["scope"] and generation is not None:
        raise ValueError("DR_EXPORT_SCOPE_MISMATCH")
    if generation == previous and scope and (scope != current.get("scope") or direction != current.get("direction")):
        raise ValueError("DR_EXPORT_SCOPE_MISMATCH")
    if generation is None:
        if previous and not (operation == "STOP" and current.get("operation") == "STOP"):
            raise ValueError("DR_EXPORT_STALE_GENERATION: legacy command cannot override managed ownership")
        return previous
    if isinstance(generation, bool) or not isinstance(generation, int) or generation <= 0:
        raise ValueError("DR_EXPORT_INVALID_GENERATION")
    if generation < previous or (generation == previous and current.get("operation") != operation):
        raise ValueError("DR_EXPORT_STALE_GENERATION")
    if generation == previous and operation == "START" and current.get("fingerprint") not in (None, fingerprint):
        raise ValueError("DR_EXPORT_RESOURCE_MISMATCH")
    write_receipt(path, {"generation": generation, "operation": operation, "scope": scope,
                         "direction": direction, "fingerprint": fingerprint})
    return generation


def write_receipt(path, document):
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_suffix(".tmp")
    with open(temp, "w", encoding="utf-8", opener=private_file) as out:
        json.dump(document, out, sort_keys=True, separators=(",", ":"))
        out.write("\n")
        out.flush()
        os.fsync(out.fileno())
    os.replace(temp, path)
    fd = os.open(path.parent, os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def private_file(path, flags):
    return os.open(path, flags, 0o600)


class BackingChanged(ValueError):
    pass


def backing_identity(backend):
    if backend.startswith("rbd:"):
        spec = backend.removeprefix("rbd:")
        info = json.loads(subprocess.check_output(
            ["rbd", "info", "--format", "json", spec], timeout=20, text=True))
        if not info.get("id") or not info.get("block_name_prefix"):
            raise BackingChanged("RBD image identity is unavailable")
        return ["rbd", info["id"], info["block_name_prefix"]]
    path = Path(backend)
    details = path.lstat()
    if stat.S_ISREG(details.st_mode):
        # A shared filesystem can have a different st_dev on each host.
        fsid = subprocess.check_output(["stat", "-f", "-c", "%i", "--", backend], text=True).strip()
        birth = subprocess.check_output(["stat", "-c", "%w", "--", backend], text=True).strip()
        return ["file", fsid, details.st_ino, birth]
    if stat.S_ISBLK(details.st_mode):
        return ["block", details.st_rdev, details.st_ino]
    raise BackingChanged("Backing is not a regular file, RBD image or block device")


def backing_matches(backend, expected, *, missing_ok=False):
    try:
        actual = backing_identity(backend)
    except FileNotFoundError:
        if missing_ok and not backend.startswith("rbd:"):
            return False
        raise
    except subprocess.CalledProcessError as exc:
        if missing_ok and backend.startswith("rbd:") and exc.returncode == 2:
            return False
        raise
    if actual != expected:
        raise BackingChanged(f"Physical backing changed for {backend}")
    return True


def disk_receipt(root, lane, device, backend, mode, expected=""):
    key = hashlib.sha256(f"{lane}\0{device}\0{backend}".encode()).hexdigest()
    path = Path(root) / "backings" / f"{key}.json"
    if not path.exists() and mode == "check" and not expected:
        return ""
    try:
        identity = backing_identity(backend)
    except (OSError, subprocess.SubprocessError, ValueError) as exc:
        raise BackingChanged(f"Cannot establish target backing identity for {device}") from exc
    fingerprint = hashlib.sha256(json.dumps(identity, separators=(",", ":")).encode()).hexdigest()
    if expected and expected != fingerprint:
        raise BackingChanged(f"Target backing identity changed for {device}")
    if path.exists():
        if json.loads(path.read_text()).get("fingerprint") != fingerprint:
            raise BackingChanged(f"Target backing identity changed for {device}")
    elif mode == "claim":
        write_receipt(path, {"fingerprint": fingerprint})
    elif mode == "require":
        raise BackingChanged(f"Target backing receipt is missing for {device}")
    return fingerprint


def validate_listener(pid, pid_file, name, backend):
    args = Path(f"/proc/{int(pid)}/cmdline").read_bytes().decode().strip("\0").split("\0")
    if (os.path.basename(args[0]) != "qemu-nbd" or args[-1] != backend
            or args[args.index("--pid-file") + 1] != pid_file
            or args[args.index("--export-name") + 1] != name):
        raise BackingChanged("Existing listener does not match the admitted export")
    if not backend.startswith("rbd:"):
        expected = os.stat(backend)
        for entry in Path(f"/proc/{pid}/fd").iterdir():
            try:
                actual = entry.stat()
            except FileNotFoundError:
                continue
            if (actual.st_dev, actual.st_ino) == (expected.st_dev, expected.st_ino):
                break
        else:
            raise BackingChanged("Existing listener holds a different file")


def running(root, manifest):
    current = json.loads(Path(manifest).read_text())
    items = current.get("exports", [])
    if not items:
        raise BackingChanged("Export manifest has no disks")
    owner = Path(root) / "ownership.json"
    ownership = json.loads(owner.read_text()) if owner.exists() else {}
    lane = ownership.get("direction") or "FORWARD"
    if (current.get("exportGeneration") or 0) != ownership.get("generation", 0):
        raise BackingChanged("Export manifest does not identify the current generation")
    for item in items:
        disk_receipt(root, lane, item["device"], item["backend"], "require")
        pid_file = item["pidFile"]
        validate_listener(Path(pid_file).read_text().strip(), pid_file, item["name"], item["backend"])
        with socket.create_connection((item["host"], item["port"]), timeout=1):
            pass


def serve(root, lane, device, backend, generation, *command):
    if (Path(root) / "release.json").exists():
        raise BackingChanged("Export launch belongs to a released Plan")
    owner = Path(root) / "ownership.json"
    if owner.exists():
        current = json.loads(owner.read_text())
        if (current["generation"], current["operation"]) != (int(generation), "START"):
            raise BackingChanged("Export launch belongs to a superseded generation")
    elif generation != "0":
        raise BackingChanged("Export ownership receipt is missing")
    disk_receipt(root, lane, device, backend, "require")
    os.execvp(command[0], command)


def acknowledgment(root):
    current = json.loads((Path(root) / "ownership.json").read_text())
    result = {"ownershipProtocol": 2 if current.get("scope") else 1, "exportGeneration": current["generation"]}
    if current.get("scope"):
        result.update(exportAuthorityScope=current["scope"], exportDirection=current["direction"])
    return result


def records(plan, root, requested, runtime_manifest):
    """Recover ownership even if start crashed before publishing its manifest."""
    result = {}
    compact = lambda text: re.sub(r"[^A-Za-z0-9]", "", text)
    def add(device, original=None):
        if not isinstance(device, str) or not device:
            raise ValueError("DR_EXPORT_OWNER_EVIDENCE_INVALID")
        unit = "ablestack-vm-ftctl-dr-export-" + hashlib.sha256((plan+":"+device).encode()).hexdigest()[:20] + ".service"
        pid = "/run/ablestack-vm-ftctl/nbd-" + compact(plan) + "-" + compact(device) + ".pid"
        if original and (original.get("unitName", unit) != unit or original.get("pidFile", pid) != pid):
            raise ValueError("DR_EXPORT_OWNER_EVIDENCE_MISMATCH")
        result[device] = {"device": device, "unitName": unit, "pidFile": pid}
    for name in (runtime_manifest, str(Path(root)/"exports.json")):
        path = Path(name)
        if path.is_file():
            data = json.loads(path.read_text())
            if data.get("planUuid", plan) != plan:
                raise ValueError("DR_EXPORT_OWNER_PLAN_MISMATCH")
            for item in data.get("exports", []):
                add(item.get("device"), item)
    for name in (str(Path(root)/"profile.json"), requested):
        path = Path(name) if name else None
        if path and path.is_file():
            data = json.loads(path.read_text())
            for disk in data.get("mapping", {}).get("disks", []):
                add(disk.get("device") or disk.get("cbtDiskId") or disk.get("sourceDiskRef"))
    return list(result.values())


if __name__ == "__main__":
    try:
        if sys.argv[1] == "ack":
            print(json.dumps(acknowledgment(sys.argv[2])))
        elif sys.argv[1] == "backing":
            print(disk_receipt(*sys.argv[2:]))
        elif sys.argv[1] == "listener":
            validate_listener(*sys.argv[2:])
        elif sys.argv[1] == "running":
            running(*sys.argv[2:])
        elif sys.argv[1] == "serve":
            serve(*sys.argv[2:])
        elif sys.argv[1] == "records":
            for item in records(*sys.argv[2:6]):
                print(json.dumps(item))
        else:
            print(gate(*sys.argv[1:4]))
    except BackingChanged as exc:
        print(f"DR_TARGET_ARTIFACT_CHANGED: {exc}", file=sys.stderr)
        sys.exit(119)
    except (ValueError, OSError, TypeError, IndexError, KeyError) as exc:
        print(str(exc), file=sys.stderr)
        sys.exit(93)
