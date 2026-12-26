# SPDX-License-Identifier: Apache-2.0
import sys
import unittest
import json
from pathlib import Path
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib' / 'ftctl'))
import xcolo_krbd as k
import xcolo_settlement as s
from xcolo_release import Disk, ReleaseError


class KrbdTest(unittest.TestCase):
    def test_mapping_names(self):
        self.assertEqual(k.endpoint('/dev/rbd//p/img'), k.endpoint('/dev/rbd/p/img'))
        self.assertNotEqual(k.endpoint('/dev/rbd/p/img'), k.endpoint('/dev/rbd/p/other'))
        for invalid in ('/dev/sdb', '/dev/rbd/p/..', '/dev/rbd/p/x/y', '/dev/rbd/p/n,s', '/dev/rbd/p/i@s'):
            with self.assertRaises(ValueError):
                k.endpoint(invalid)

    def test_reject_other_socket(self):
        with self.assertRaisesRegex(ValueError, 'socket'):
            k.verify('/dev/rbd/p/img', 'nbd+unix:///krbd?socket=/tmp/other', 'vm')

    def test_generation_mismatch(self):
        with patch.object(k, 'read_owner', return_value=({'mapping': 1, 'vm': 'other'}, None)), \
                patch.object(k, 'mapping', return_value=1):
            with self.assertRaisesRegex(ValueError, 'ownership'):
                k.verify('/dev/rbd/p/img', 'nbd+unix:///krbd?socket=' + str(k.endpoint('/dev/rbd/p/img')), 'vm')

    def test_release_checks_child(self):
        disk = Disk(Path('/unused'), 'sda|/dev/rbd/p/img|raw', 'nbd0', 'vm')
        graph = Mock(roots={disk.base})
        graph.children.return_value = {'adapter'}
        nodes = {disk.base: {'drv': 'raw'}, 'adapter': {'drv': 'nbd', 'image': {'filename': 'bad'}}}
        with self.assertRaises(ReleaseError):
            disk.verify(graph, nodes)
        with patch.object(k, 'verify') as checked:
            self.assertEqual(disk.verify(graph, nodes), disk.base)
            checked.assert_called_once_with(disk.path, 'bad', 'vm')
            graph.children.return_value.add('other')
            with self.assertRaises(ReleaseError):
                disk.verify(graph, nodes)

    def test_quarantine_rejects_allocated_or_ambiguous(self):
        empty = dict(start=0, length=4096, depth=0, zero=True, data=False, present=False)
        for changes in ({}, {'present': True}, {'data': True}, {'zero': False}, {'length': 512}):
            with patch.object(s, 'facts', return_value=[1, 2, 3]), \
                    patch.object(s, 'command', side_effect=['{"virtual-size":4096}', '',
                                                           json.dumps([dict(empty, **changes)])]):
                if changes:
                    with self.assertRaises(ReleaseError):
                        s.verify_empty_overlay('overlay', 4096)
                else:
                    self.assertEqual(s.verify_empty_overlay('overlay', 4096), [1, 2, 3])
