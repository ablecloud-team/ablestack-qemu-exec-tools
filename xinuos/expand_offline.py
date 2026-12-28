#!/usr/bin/python3
# Copyright 2026 ABLECLOUD. Apache-2.0.
"""Offline disk preparation for a stopped, exclusively held reference QCOW2.

Apply only after the hypervisor has expanded the volume. Preserve the
original two label sectors together before writes. Guest fsadm is separate.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess

from layout import VTOC, plan, require


def update(handle, family, backup):
    size = handle.get_size()
    read = handle.pread
    result = plan(family, size, read)
    if result is None:
        print('Label already at requested capacity')
        return
    mbr, vtoc, length = result
    old = {offset: bytes(read(512, offset)) for offset in (0, VTOC)}
    if backup is None:
        print('Preview only. Target root sectors:', length)
        return
    with open(backup, 'xb') as out:
        out.write(old[0] + old[VTOC])
        out.flush()
        os.fsync(out.fileno())
    require(plan(family, size, read) == result, 'layout changed')
    try:
        for offset, sector in [(0, mbr), (VTOC, vtoc)]:
            handle.pwrite(sector, offset)
            handle.flush()
            require(read(512, offset) == sector, 'write mismatch')
        require(plan(family, size, read) is None, 'layout verification')
    except Exception:
        for offset, sector in old.items():
            handle.pwrite(sector, offset)
        handle.flush()
        raise
    print('New root sectors:', length)


def main():
    import nbd
    arg = argparse.ArgumentParser(description=__doc__)
    arg.add_argument('family', choices=['unixware', 'openserver'])
    arg.add_argument('disk', type=Path)
    arg.add_argument('--apply-with-backup', type=Path)
    args = arg.parse_args()
    os.umask(0o077)
    disk = args.disk.resolve(strict=True)
    require(disk.is_file(), 'regular file required')
    info = json.loads(subprocess.check_output(['qemu-img', 'info', '--output=json', str(disk)]))
    require(info['format'] == 'qcow2' and not info.get('snapshots') and
            not info.get('backing-filename') and not info['format-specific']['data'].get('data-file'),
            'standalone QCOW2 required')
    handle = nbd.NBD()
    handle.connect_systemd_socket_activation(['qemu-nbd', '-f', 'qcow2', str(disk)])
    try:
        update(handle, args.family, args.apply_with_backup)
    finally:
        handle.shutdown()


if __name__ == '__main__':
    main()
