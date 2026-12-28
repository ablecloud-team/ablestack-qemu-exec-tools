#!/usr/bin/python3
"""Grow the single-disk Solaris 10 x86 SMI layout used by ABLESTACK."""
import functools
import operator
import os
from pathlib import Path
import re
import struct
import subprocess

CYL = 255 * 63
BLOCK = 512


def require(condition):
    if not condition:
        raise ValueError("unsupported or inconsistent Solaris root geometry")


def checksum(label):
    return functools.reduce(operator.xor, struct.unpack('<256H', label))


def plan(read, capacity):
    mbr = bytearray(read(0))
    label = bytearray(read(CYL + 1))
    require(len(mbr) == BLOCK and mbr[510:] == b'\x55\xaa')
    require(mbr[446] == 128 and mbr[450] == 191 and mbr[462:510] == bytes(48))
    require(struct.unpack_from('<I', label, 12)[0] == 0x600ddeee)
    require(struct.unpack_from('<HH', label, 28) == (512, 16))
    require(struct.unpack_from('<H', label, 508)[0] == 0xdabe and not checksum(label))
    physical, old, alt, heads, sectors = struct.unpack_from('<5I', label, 456)
    require((physical, alt, heads, sectors) == (old+2, 2, 255, 63))
    require(struct.unpack_from('<II', mbr, 454) == (CYL, physical*CYL))
    require(old > 1 and (physical+1)*CYL <= capacity < 2**32)
    slices = {0: (2, 0, CYL, (old-1)*CYL), 2: (5, 0, 0, old*CYL), 8: (1, 1, 0, CYL)}
    for idx in range(16):
        require(struct.unpack_from('<HHII', label, 72+12*idx) == slices.get(idx, (0, 0, 0, 0)))
    new = capacity // CYL - 3
    if new == old:
        return []
    for offset in range(1, 10, 2):
        require(read((old+3)*CYL-63+offset) == label)
    name = ('DEFAULT cyl %d alt 2 hd 255 sec 63' % old).encode()
    require(label[328:456].rstrip(b'\0') == name)
    label[328:456] = ('DEFAULT cyl %d alt 2 hd 255 sec 63' % new).encode().ljust(128, b'\0')
    struct.pack_into('<I', mbr, 458, (new+2)*CYL)
    struct.pack_into('<I', label, 80, (new-1)*CYL)
    struct.pack_into('<I', label, 104, new*CYL)
    struct.pack_into('<II', label, 456, new+2, new)
    label[510:] = bytes(2)
    struct.pack_into('<H', label, 510, checksum(label))
    require(not checksum(label))
    return [((new+3)*CYL-63+i, label) for i in range(1, 10, 2)] + [(0, mbr), (CYL+1, label)]


def output(*args):
    return subprocess.check_output(args, text=True, env={'LC_ALL': 'C', 'PATH': '/usr/sbin:/usr/bin'})


def main():
    require(os.uname().release == '5.10')
    pool = output('/usr/sbin/zpool', 'status', 'rpool')
    rows = re.findall(r'^\s+(\S+)\s+(\w+)\s+\d+\s+\d+\s+\d+', pool, re.M)
    require(len(rows) == 2 and rows[0] == ('rpool', 'ONLINE') and rows[1][1] == 'ONLINE')
    leaf = rows[1][0]
    require(re.fullmatch(r'c\d+t0d0s0', leaf))
    disk = leaf[:-2]
    raw = '/dev/rdsk/'+disk+'p0'
    require('/pci@0,0/pci1af4,1100@4/disk@0,0:' in os.path.realpath(raw))
    info = output('/usr/bin/iostat', '-En', disk)
    sizes = re.findall(r'<(\d+) bytes>', info)
    require(len(sizes) == 1 and 'QEMU HARDDISK' in info)
    capacity = int(sizes[0]) // BLOCK
    with open(raw, 'r+b', buffering=0) as device:
        def read(sector):
            device.seek(sector*BLOCK)
            data = device.read(BLOCK)
            require(len(data) == BLOCK)
            return data
        updates = plan(read, capacity)
        if updates:
            read(capacity-1)
            saved = {sector: read(sector) for sector, _ in updates}
            backup = Path('/var/db/ablestack-smi-%d' % capacity)
            with backup.open('xb') as stream:
                for sector, data in saved.items():
                    stream.write(struct.pack('<Q', sector)+data)
                stream.flush()
                os.fsync(stream.fileno())
            for sector, data in updates:
                require(read(sector) == saved[sector])
                device.seek(sector*BLOCK)
                require(device.write(data) == BLOCK and read(sector) == data)
    # Solaris 10 caches the in-core label. Reopen the backup slice to
    # refresh the driver's view before asking ZFS to reopen its vdev.
    table = output('/usr/sbin/prtvtoc', '/dev/rdsk/'+disk+'s2')
    rows = re.findall(r'^\s*0\s+2\s+00\s+(\d+)\s+(\d+)\s+', table, re.M)
    require(rows == [(str(CYL), str((capacity // CYL - 4)*CYL))])
    output('/usr/sbin/zpool', 'online', '-e', 'rpool', leaf)
    size = output('/usr/sbin/zpool', 'list', '-H', '-o', 'size', 'rpool').strip()
    require(size[-1] in 'GT')
    actual = float(size[:-1]) * (1024**3 if size[-1] == 'G' else 1024**4)
    require(actual >= (capacity // CYL - 4)*CYL*BLOCK * 0.99 - 256*1024*1024)


if __name__ == '__main__':
    main()
