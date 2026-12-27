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


def serve(vm, generation, path):
    sock = endpoint(path)
    device = mapping(path)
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


def start(vm, generation, path):
    sock = endpoint(path)
    unit = sock.parent.name
    expected = mapping(path)
    # Never replace an existing writer or remove someone else's socket.
    if not sock.parent.exists():
        subprocess.run(["systemd-run", "--quiet", "--collect", "--unit=" + unit,
                        "--property=RuntimeDirectory=" + unit, "--property=RuntimeDirectoryMode=0711",
                        sys.executable, str(Path(__file__).resolve()), "serve", vm, generation, path],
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
    parser.add_argument("action", choices=["start", "serve", "path", "verify-promoted"])
    parser.add_argument("vm")
    parser.add_argument("generation")
    parser.add_argument("path")
    args = parser.parse_args()
    args.path = normalize(args.path)
    try:
        require(re.fullmatch(r"[\w.-]+", args.vm) and
                re.fullmatch(r"[\w.-]+", args.generation), "invalid adapter owner")
        if args.action == "path":
            print(endpoint(args.path))
        elif args.action == "verify-promoted":
            sock = endpoint(args.path)
            owner, _ = read_owner(sock)
            require(owner["generation"] == args.generation, "wrong promoted generation")
            verify(args.path, "nbd+unix:///krbd?socket=" + str(sock), args.vm)
            print(sock)
        elif args.action == "start":
            start(args.vm, args.generation, args.path)
        else:
            serve(args.vm, args.generation, args.path)
    except (ValueError, KeyError, OSError, subprocess.SubprocessError) as exc:
        sys.exit("krbd adapter: " + str(exc))
