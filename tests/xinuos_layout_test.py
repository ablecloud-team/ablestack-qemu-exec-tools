# Copyright 2026 ABLECLOUD. Apache-2.0.
import struct
import unittest

from xinuos.layout import BASE_END, CYLINDER, ENTRY, LAYOUTS, VTOC, plan


def reference(family):
    m, v = bytearray(512), bytearray(512)
    m[510:] = b'\x55\xaa'
    m[446], m[450] = 128, 99
    struct.pack_into('<II', m, 454, 63, BASE_END - 63)
    struct.pack_into('<II', v, 4, 0xca5e600d, 5)
    struct.pack_into('<4I', v, 24, 4177, 255, 63, 512)
    struct.pack_into('<II', v, 156, 0x600ddeee, 4)
    struct.pack_into('<H', v, 172, 16)
    for i, row in LAYOUTS[family].items():
        ENTRY.pack_into(v, 216 + 12*i, *row)
    return {0: m, VTOC: v}


class Growth(unittest.TestCase):
    def test_growth(self):
        for family, expected in [('unixware', 80628500), ('openserver', 80605408)]:
            disk = reference(family)
            read = lambda n, off: disk.get(off, bytes(n))
            self.assertIsNone(plan(family, 32 << 30, read))
            m, v, size = plan(family, 40 << 30, read)
            self.assertEqual(size, expected)
            disk.update({0: m, VTOC: v})
            self.assertIsNone(plan(family, 40 << 30, read))
            with self.assertRaises(ValueError):
                plan(family, 32 << 30, read)

    def test_fail_closed(self):
        disk = reference('unixware')
        read = lambda n, off: disk.get(off, bytes(n))
        with self.assertRaises(ValueError):
            plan('openserver', 40 << 30, read)
        for start in (67096733, 67096733 + 1044 * CYLINDER):
            disk[start * 512] = b'x'
            with self.assertRaises(ValueError):
                plan('unixware', 40 << 30, read)
            del disk[start * 512]
        for offset, index in [(0, 462), (VTOC, 216), (VTOC, 216 + 4*12), (VTOC, 156)]:
            disk[offset][index] ^= 1
            with self.assertRaises(ValueError):
                plan('unixware', 40 << 30, read)
            disk[offset][index] ^= 1


class WriteTest(unittest.TestCase):
    def test_rollback(self):
        import sys
        import tempfile
        from pathlib import Path
        sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'xinuos'))
        from expand_offline import update

        class Handle:
            failed = False
            disk = reference('openserver')

            def get_size(self):
                return 40 << 30

            def pread(self, n, off):
                return self.disk[off]

            def flush(self):
                pass

            def pwrite(self, data, off):
                if off and not self.failed:
                    self.failed = True
                    raise IOError()
                self.disk[off] = data

        h = Handle()
        with tempfile.TemporaryDirectory() as d:
            with self.assertRaises(IOError):
                update(h, 'openserver', Path(d) / 'backup')
            self.assertEqual(h.disk, reference('openserver'))
            update(h, 'openserver', Path(d) / 'retry')
            self.assertIsNone(plan('openserver', h.get_size(), h.pread))
