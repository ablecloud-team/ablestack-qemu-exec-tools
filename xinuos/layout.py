"""Plan an offline VTOC change on the two supported LSI reference layouts.

Caller supplies the unmounted, exclusive disk. No data or live volume moves.
All locations and lengths are expressed in 512-byte sectors.
"""
# Copyright 2026 ABLECLOUD. Apache-2.0.
import struct

CYLINDER = 255 * 63
VTOC = (63 + 29) * 512
SECTOR = 512
BASE_END = 4177 * CYLINDER
ENTRY = struct.Struct('<HHII')
LAYOUTS = {
    'unixware': {
        0: (5, 513, 63, 67103442), 1: (2, 512, 3240093, 63856640),
        2: (3, 513, 84125, 3155968), 7: (1, 513, 63, 34),
        8: (13, 513, 97, 2048), 10: (9, 512, 2205, 81920),
        15: (15, 513, 67096733, 2048)},
    'openserver': {
        0: (9, 512, 32067, 81918), 1: (3, 513, 113985, 3155966),
        2: (2, 512, 3269951, 63833548), 7: (5, 513, 16065, 67087440),
        13: (1, 513, 16065, 16002)}
}


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def slices(family, end):
    result = {}
    for idx, (tag, flags, start, length) in LAYOUTS[family].items():
        if tag in (2, 5):
            length += end - BASE_END
        elif tag == 15:
            start += end - BASE_END
        result[idx] = (tag, flags, start, length)
    return result


def plan(family, size, read):
    require(family in LAYOUTS, 'unknown guest')
    require(32 * 2**30 <= size < 2**40 and size % SECTOR == 0, 'disk size')
    mbr = bytearray(read(512, 0))
    vtoc = bytearray(read(512, VTOC))
    require(mbr[510:] == b'\x55\xaa' and mbr[446] == 128 and mbr[450] == 99
            and not any(mbr[462:510]), 'not a single active UNIX partition')
    first, count = struct.unpack_from('<II', mbr, 454)
    old = first + count
    end = size // SECTOR // CYLINDER * CYLINDER
    require(first == 63 and old % CYLINDER == 0 and BASE_END <= old <= end, 'geometry')
    require(struct.unpack_from('<II', vtoc, 4) == (0xca5e600d, 5) and
            struct.unpack_from('<4I', vtoc, 24) == (old // CYLINDER, 255, 63, 512)
            and struct.unpack_from('<II', vtoc, 156) == (0x600ddeee, 4)
            and struct.unpack_from('<H', vtoc, 172)[0] == 16, 'pdinfo/VTOC')
    current = slices(family, old)
    for i in range(16):
        require(ENTRY.unpack_from(vtoc, 216 + 12*i) == current.get(i, (0,)*4),
                'unexpected slice %d' % i)
    if old == end:
        return None
    target = slices(family, end)
    if 15 in current:
        for table in (current, target):
            _, _, start, length = table[15]
            require(read(length * SECTOR, start * SECTOR) == bytes(length * SECTOR),
                    'private volume metadata present')
    for i, entry in target.items():
        ENTRY.pack_into(vtoc, 216 + 12*i, *entry)
    struct.pack_into('<I', vtoc, 24, end // CYLINDER)
    struct.pack_into('<I', mbr, 458, end - first)
    return bytes(mbr), bytes(vtoc), next(x[3] for x in target.values() if x[0] == 2)
