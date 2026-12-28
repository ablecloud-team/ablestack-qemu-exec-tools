import runpy
import struct
import unittest
from pathlib import Path

g = runpy.run_path(str(Path(__file__).resolve().parents[1]/'solaris/ablestack-grow10.py'))
c = g['CYL']


class Growth(unittest.TestCase):
    def setUp(self):
        m, v = bytearray(512), bytearray(512)
        m[446], m[450], m[510:] = 128, 191, b'\x55\xaa'
        struct.pack_into('<II', m, 454, c, 4176*c)
        struct.pack_into('<I', v, 12, 0x600ddeee)
        struct.pack_into('<HH', v, 28, 512, 16)
        for idx, row in {0:(2,0,c,4173*c),2:(5,0,0,4174*c),8:(1,1,0,c)}.items():
            struct.pack_into('<HHII',v,72+12*idx,*row)
        struct.pack_into('<128s',v,328,b'DEFAULT cyl 4174 alt 2 hd 255 sec 63')
        struct.pack_into('<5I',v,456,4176,4174,2,255,63)
        struct.pack_into('<H',v,508,0xdabe)
        struct.pack_into('<H',v,510,g['checksum'](v))
        self.m,self.v=m,v

    def read(self,n):
        return self.v if n else self.m

    def test_growth(self):
        result=dict(g['plan'](self.read,40*2097152-1))
        self.assertEqual(len(result),7)
        self.assertEqual(struct.unpack_from('<II',result[c+1],76),(c,83811105))
        self.assertFalse(g['checksum'](result[c+1]))
        self.assertEqual(g['plan'](result.__getitem__,40*2097152-1),[])

    def test_refuse(self):
        for sector,offset in [(self.m,462),(self.v,72),(self.m,450),(self.v,510)]:
            sector[offset]^=1
            self.assertRaises(ValueError,g['plan'],self.read,40*2097152)
            sector[offset]^=1
        self.assertRaises(ValueError,g['plan'],self.read,20*2097152)
