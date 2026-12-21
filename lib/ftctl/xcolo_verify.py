#!/usr/bin/env python3
"""Compare bounded logical views of an immutable X-COLO seed, never file offsets."""
import hashlib
import json
import os
import re
import stat
import subprocess
import sys
import time
from urllib.parse import urlsplit

MIB = 1 << 20
SECTOR = 512
WINDOWS = 29


def ranges(size, key):
    if size <= 0 or size % SECTOR:
        raise ValueError("invalid size")
    if size <= 32 * MIB:
        if size < 1024:
            raise ValueError("image too small to sample")
        yield 0, min(MIB, max(SECTOR, size // 4 // SECTOR * SECTOR))
        if size >= 4096:
            yield size - SECTOR, SECTOR
        return
    yield 0, 2 * MIB
    width, extra = divmod((size - 3 * MIB) // SECTOR, WINDOWS)
    start = 2 * MIB
    for i in range(WINDOWS):
        sectors = width + int(i < extra)
        number = int.from_bytes(hashlib.sha256(f"{key}:{i}".encode()).digest()[:8], "big")
        yield start + SECTOR * (number % (sectors - MIB // SECTOR + 1)), MIB
        start += sectors * SECTOR
    yield size - MIB, MIB


def nbd_options(uri):
    url = urlsplit(uri)
    if (url.scheme != "nbd" or not url.port or not url.hostname or url.username
            or url.query or url.fragment or not re.fullmatch(r"/ftctl-xcolo-seed-[\w.-]+", url.path)
            or not re.fullmatch(r"[\w.:-]+", url.hostname)):
        raise ValueError("unexpected export")
    return (f"driver=nbd,server.type=inet,server.host={url.hostname},"
            f"server.port={url.port},export={url.path[1:]}")


def target_options(path, fmt):
    info = os.stat(path)
    if not os.path.isabs(path) or ',' in path:
        raise ValueError("invalid path")
    if fmt == "raw" and stat.S_ISBLK(info.st_mode):
        driver = "host_device"
    elif fmt in ("qcow2", "raw") and stat.S_ISREG(info.st_mode):
        driver = "file"
    else:
        raise ValueError("invalid target")
    return f"driver={fmt},file.driver={driver},file.filename={path}", (info.st_dev, info.st_ino, info.st_rdev)


def view(opts, start, length):
    return f"driver=raw,offset={start},size={length}," + ",".join(
        "file." + part for part in opts.split(","))


def local_options(path, fmt):
    if path.startswith('rbd:') and fmt == "raw":
        pool, image = path[4:].split('/', 1)
        if not all(re.fullmatch(r"[A-Za-z0-9_.-]+", item) for item in (pool, image)):
            raise ValueError("invalid RBD spec")
        return f"driver=raw,file.driver=rbd,file.pool={pool},file.image={image}", path
    return target_options(path, fmt)


def compare(uri, path, fmt, size, key, local=None, paused=False):
    deadline = time.monotonic() + 60

    def run(*args):
        return subprocess.run(["qemu-img", args[0], *(["-U"] if paused else []), *args[1:]], capture_output=True,
                              timeout=max(0, deadline - time.monotonic()), env=dict(os.environ, LC_ALL="C"))

    if local:
        src, original = local_options(uri, local)
    else:
        src = nbd_options(uri)
    dst, identity = local_options(path, fmt)
    for opts in (src, dst):
        p = run("info", "--output=json", "--image-opts", opts)
        if p.returncode:
            return 2
        data = json.loads(p.stdout)
        if local and size is None:
            size = data["virtual-size"]
        if data.get("virtual-size") != size or (not local and data.get("backing-filename")):
            return 2
    for offset, length in ranges(size, key):
        p = run("compare", "--image-opts", view(src, offset, length), view(dst, offset, length))
        if p.returncode:
            match = re.search(rb"offset\s+(\d+)", p.stdout + p.stderr)
            if p.returncode == 1 and match and int(match[1]) < length:
                print("Content mismatch at offset", offset + int(match[1]))
            return p.returncode if p.returncode in (1, 2, 3, 4) else 4
    if local and local_options(uri, local)[1] != original:
        return 2
    return 0 if local_options(path, fmt)[1] == identity else 2


if __name__ == "__main__":
    try:
        if sys.argv[1] in ("--pair", "--paused"):
            flag, source_fmt, target_fmt, source, target = sys.argv[1:]
            sys.exit(compare(source, target, target_fmt, None, source + ":" + target,
                             source_fmt, flag == "--paused"))
        source, target, format_name, capacity, generation = sys.argv[1:]
        sys.exit(compare(source, target, format_name, int(capacity), generation))
    except (OSError, ValueError, subprocess.SubprocessError):
        sys.exit(4)
