import runpy
import unittest
from pathlib import Path

media = runpy.run_path(str(Path(__file__).resolve().parents[1] / 'solaris/ablestack-init.py'))['solaris10_media']


def device(name, product, size):
    return (f'{name}  Soft Errors: 0 Hard Errors: 0 Transport Errors: 0\n'
            f'Vendor: QEMU   Product: QEMU {product}    Revision: 2.5+\n'
            f'Size: 0.00GB <{size} bytes>\n')


class Media(unittest.TestCase):
    def test_only_live_optical(self):
        data = (device('c1t0d0', 'HARDDISK', 34359737856)
                + device('c2t0d0', 'DVD-ROM', 0)
                + device('c2t1d0', 'DVD-ROM', 413696))
        self.assertEqual(list(media(data)), ['/dev/dsk/c2t0d0p0', '/dev/dsk/c2t1d0p0'])

    def test_no_media(self):
        data = device('c0t0d0', 'HARDDISK', 0) + device('c1t0d0', 'HARDDISK', 12345)
        self.assertEqual(list(media(data)), [])
        self.assertEqual(list(media('')), [])


if __name__ == '__main__':
    unittest.main()
