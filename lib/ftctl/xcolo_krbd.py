#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""One socket-activated local qemu-nbd per mapped FT disk. No TCP listeners."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import select
import socket
import subprocess
import sys
import time
from urllib.parse import parse_qs, urlparse

ROOT = Path("/run")
PROC = Path("/proc")
SYS = Path("/sys/block")
NBD = "/opt/ablestack/qemu/bin/qemu-nbd"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def normalize(path):
    return re.sub(r"^/dev/rbd/+", "/dev/rbd/", path)


def endpoint(path):
    path = normalize(path)
    require(re.fullmatch(r"/dev/rbd/[\w.-]+/[\w.-]+", path) and
            not {"..", "."}.intersection(path.split("/")), "invalid krbd path")
    # A mapping cannot have two independent FT writers on this host.
    name = "ftctl-krbd-" + hashlib.sha256(path.encode()).hexdigest()[:32]
    return ROOT / name / "disk.sock"


def mapping(path):
    endpoint(path)
    path = normalize(path)
    dev = Path(path).resolve(strict=True)
    require(dev.is_block_device() and dev.parent == Path("/dev") and
            re.fullmatch("rbd[0-9]+", dev.name), "not a mapped krbd device")
    d = SYS / dev.name / "device"
    fields = {k: (d / k).read_text().strip()
              for k in ("pool", "pool_ns", "name", "current_snap", "image_id", "cluster_fsid")}
    require(path == "/dev/rbd/{pool}/{name}".format(**fields) and
            not fields["pool_ns"] and fields["current_snap"] == "-" and
            fields["image_id"] and fields["cluster_fsid"], "krbd mapping mismatch")
    return dict(fields, device=str(dev), path=path)


def read_owner(sock):
    root = sock.parent
    require(root.resolve(strict=True) == root and root.stat().st_uid == 0
            and not root.stat().st_mode & 0o022, "unsafe adapter directory")
    record = root / "owner.json"
    require(not record.is_symlink() and record.stat().st_uid == 0 and
            not record.stat().st_mode & 0o022, "unsafe adapter record")
    owner = json.loads(record.read_text())
    require(sock.is_socket() and sock.lstat().st_ino == owner["inode"], "socket changed")
    proc = PROC / str(int(owner["pid"]))
    require((proc / "stat").read_text().rsplit(")", 1)[1].split()[19] == owner["birth"],
            "adapter process changed")
    return owner, proc


def verify(path, filename, vm):
    path = normalize(path)
    sock = endpoint(path)
    if filename.startswith("json:"):
        spec = json.loads(filename[5:])
        server = spec.get("server", {})
        require(spec.get("driver") == "nbd" and server.get("type") == "unix"
                and server.get("path") == str(sock), "wrong krbd NBD server")
    else:
        url = urlparse(filename)
        require(url.scheme == "nbd+unix" and not url.netloc and
                parse_qs(url.query).get("socket") == [str(sock)], "wrong krbd NBD socket")
    owner, proc = read_owner(sock)
    current = mapping(path)
    require(owner["mapping"] == current and owner["vm"] == vm, "krbd ownership changed")
    require((proc / "exe").resolve(strict=True) == Path(NBD).resolve(strict=True)
            and (proc / "cmdline").read_bytes().split(b"\0")[-2] == path.encode()
            and any(os.path.realpath(f) == current["device"] for f in (proc / "fd").iterdir()),
            "krbd adapter no longer holds the expected disk")


def reuse_identity(path):
    """Stable Ceph identity, independent of the kernel mapping number."""
    disk = mapping(path)
    device = SYS / Path(disk["device"]).name
    size = int((device / "size").read_text()) * 512
    require(size > 0 and (device / "ro").read_text().strip() == "0", "invalid RBD geometry")
    return dict(path=disk["path"], fsid=disk["cluster_fsid"], image=disk["image_id"], size=size)


def require_idle(path):
    disk = mapping(path)
    device = SYS / Path(disk["device"]).name
    require(not endpoint(path).parent.exists() and not list((device / "holders").iterdir()),
            "replica adapter or holder still active")
    # The sole registered RBD watcher must be this kernel client. A device
    # can remain mapped after QEMU exits, but no process may be using it.
    client = (device / "device/client_id").read_text().strip()
    address = (device / "device/client_addr").read_text().strip()
    watchers = json.loads(subprocess.check_output(
        ["rbd", "status", disk["pool"] + "/" + disk["name"], "--format", "json"],
        timeout=8))["watchers"]
    require(len(watchers) == 1 and "client" + str(watchers[0]["client"]) == client
            and watchers[0]["address"] == address, "ambiguous RBD watcher")
    result = subprocess.run(["fuser", disk["device"]], capture_output=True, timeout=5)
    require(result.returncode == 1 and not result.stdout.strip() and not result.stderr.strip(),
            "cannot confirm idle replica")
    fd = os.open(disk["device"], os.O_RDONLY | os.O_EXCL)
    os.close(fd)


def cutback_disks(vm, generation, records, role):
    require(generation.startswith("protect-" + vm + "-"), "invalid origin generation")
    result = {}
    paths = set()
    for row in records.splitlines():
        target, src, fmt, dst, other, size = row.split("|")
        require(re.fullmatch(r"sd[a-z]+", target) and target not in result
                and fmt == other == "raw", "unsupported or duplicate target")
        src, dst = normalize(src), normalize(dst)
        endpoint(src)
        endpoint(dst)
        require(src != dst and not paths.intersection((src, dst)), "aliased cutback disks")
        paths.update((src, dst))
        path = dst if role in ("promoted", "idle") else src
        if role in ("promoted", "receiver"):
            sock = endpoint(path)
            owner, _ = read_owner(sock)
            require(owner["generation"] == generation, "cutback owner generation changed")
            verify(path, "nbd+unix:///krbd?socket=" + str(sock), vm)
        elif role == "idle":
            require_idle(path)
        result[target] = reuse_identity(path)
        require(result[target]["size"] == int(size), "cutback disk size changed")
    require(result, "empty cutback disk set")
    return result


def verify_reuse_target(path, expected):
    require_idle(path)
    require(reuse_identity(path) == expected, "cutback replica changed before attachment")


def serve(vm, generation, path, expected=None):
    sock = endpoint(path)
    device = mapping(path)
    if expected is not None:
        require(reuse_identity(path) == expected, "stale reuse mapping")
    require(os.access(NBD, os.X_OK), "qemu-nbd unavailable")
    os.umask(0o077)
    listener = socket.socket(socket.AF_UNIX)
    listener.bind(str(sock))
    listener.listen(1)
    # The service owns its private runtime directory. Only the libvirt user
    # (or root) can connect. No writable network export is opened.
    import pwd
    conf = Path("/etc/libvirt/qemu.conf")
    user = re.search(r'(?m)^\s*user\s*=\s*"?([\w.-]+)', conf.read_text()) if conf.exists() else None
    account = user[1] if user else "qemu"
    uid = int(account) if account.isdecimal() else pwd.getpwnam(account).pw_uid
    os.chown(sock, uid, -1)
    os.chmod(sock, 0o600)
    record = dict(pid=os.getpid(), vm=vm, generation=generation, mapping=device,
                  birth=Path("/proc/self/stat").read_text().rsplit(")", 1)[1].split()[19],
                  inode=sock.stat().st_ino)
    tmp = sock.parent / "owner.tmp"
    tmp.write_text(json.dumps(record))
    tmp.replace(sock.parent / "owner.json")
    # No client on a failed boot: expire without ever opening the block device.
    if not select.select([listener], [], [], 180)[0]:
        return
    require(mapping(path) == device, "krbd changed before connection")
    os.dup2(listener.fileno(), 3)
    os.set_inheritable(3, True)
    os.environ.update(LISTEN_PID=str(os.getpid()), LISTEN_FDS="1")
    # No --persistent: the device is released as soon as the VM disconnects.
    os.execv(NBD, [NBD, "--shared=1", "--export-name=krbd", "--cache=none", "--format=raw", path])


def start(vm, generation, path, proof=None):
    sock = endpoint(path)
    unit = sock.parent.name
    expected = mapping(path)
    if proof is not None:
        verify_reuse_target(path, proof)
    # Never replace an existing writer or remove someone else's socket.
    if not sock.parent.exists():
        subprocess.run(["systemd-run", "--quiet", "--collect", "--unit=" + unit,
                        "--property=RuntimeDirectory=" + unit, "--property=RuntimeDirectoryMode=0711",
                        sys.executable, str(Path(__file__).resolve()), "serve", vm, generation, path,
                        *([] if proof is None else ["--proof", json.dumps(proof)])],
                       check=True, timeout=15)
    for _ in range(60):
        if (sock.parent / "owner.json").exists():
            owner, proc = read_owner(sock)
            args = (proc / "cmdline").read_bytes().split(b"\0")
            require(owner["vm"] == vm and owner["generation"] == generation
                    and owner["mapping"] == expected and b"serve" in args
                    and str(Path(__file__).resolve()).encode() in args, "adapter already owned")
            print(str(sock))
            return
        time.sleep(.1)
    raise ValueError("krbd adapter not ready")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["start", "serve", "path", "verify-promoted",
                                              "local", "promoted", "idle", "receiver"])
    parser.add_argument("vm")
    parser.add_argument("generation")
    parser.add_argument("path")
    parser.add_argument("--proof", type=json.loads)
    args = parser.parse_args()
    args.path = normalize(args.path)
    try:
        require(re.fullmatch(r"[\w.-]+", args.vm) and
                re.fullmatch(r"[\w.-]+", args.generation), "invalid adapter owner")
        if args.action in ("local", "promoted", "idle", "receiver"):
            print(json.dumps(cutback_disks(args.vm, args.generation, args.path, args.action), sort_keys=True))
        elif args.action == "path":
            print(endpoint(args.path))
        elif args.action == "verify-promoted":
            sock = endpoint(args.path)
            owner, _ = read_owner(sock)
            require(owner["generation"] == args.generation, "wrong promoted generation")
            verify(args.path, "nbd+unix:///krbd?socket=" + str(sock), args.vm)
            print(sock)
        elif args.action == "start":
            start(args.vm, args.generation, args.path, args.proof)
        else:
            serve(args.vm, args.generation, args.path, args.proof)
    except (ValueError, KeyError, OSError, subprocess.SubprocessError) as exc:
        sys.exit("krbd adapter: " + str(exc))
