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


class CutbackTest(unittest.TestCase):
    def test_vlan_restore_and_owner(self):
        import tempfile
        import xcolo_cutback as cut
        xml = "<domain><devices><interface type='bridge'><source bridge='brbond0-254'/></interface></devices></domain>"
        with tempfile.TemporaryDirectory() as root:
            net = Path(root)
            bridge = net / 'brbond0-254'
            (net / 'bond0').mkdir()

            def create(args, **kwargs):
                self.assertEqual(args[1:], ['-o', 'add', '-v', '254', '-p', 'bond0', '-b', 'brbond0-254'])
                (bridge / 'brif' / 'bond0.254').mkdir(parents=True)
                (net / 'bond0.254').mkdir()
                for name in ('brbond0-254', 'bond0.254'):
                    (net / name / 'flags').write_text('0x1003')
                (bridge / 'ifalias').write_text('cloudstack:vlan:bond0:254')

            with patch.object(Path, 'is_file', return_value=True), patch.object(cut.subprocess, 'run', side_effect=create) as add:
                cut.prepare_cutback_bridges(xml, xml, net)
                cut.prepare_cutback_bridges(xml, xml, net)
                with self.assertRaises(ReleaseError):
                    cut.prepare_cutback_bridges(xml, xml.replace('254', '255'), net)
                (bridge / 'ifalias').write_text('cloudstack:vlan:bond1:254')
                with self.assertRaises(ReleaseError):
                    cut.prepare_cutback_bridges(xml, xml, net)
                self.assertEqual(add.call_count, 1)

    def test_receiver_checks_original_disk(self):
        import xcolo_cutback as cut
        domain = Mock()
        domain.name = 'vm'
        name = 'ftctl-primary-parent-sda'
        domain.graph.return_value.roots = {name}
        uri = 'nbd+unix:///krbd?socket=/run/invalid'
        domain.qmp.return_value = [{'inserted': {'node-name': name, 'drv': 'raw', 'ro': False,
                                     'image': {'virtual-size': 4096, 'filename': uri}}}]
        records = [('sda', '/dev/rbd/pool/source', 'raw', '/dev/rbd/pool/target', 'raw', '4096')]
        with self.assertRaises(ReleaseError):
            cut.storage_nodes(domain, records, 'original')
        with patch.object(k, 'verify') as checked:
            self.assertEqual(cut.storage_nodes(domain, records, 'original'), {'sda': name})
            checked.assert_called_once_with('/dev/rbd/pool/source', uri, 'vm')


class CutbackReuseTest(unittest.TestCase):
    records = "sda|/dev/rbd/p/a|raw|/dev/rbd/p/b|raw|4096\nsdb|/dev/rbd/p/c|raw|/dev/rbd/p/d|raw|4096"

    def test_only_distinct_raw_mappings_and_exact_sizes(self):
        with patch.object(k, 'reuse_identity', side_effect=lambda path: dict(path=path, size=4096)):
            def check(rows):
                return k.cutback_disks('vm', 'protect-vm-1', rows, 'local')
            self.assertEqual(check(self.records)['sda']['path'], '/dev/rbd/p/a')
            for invalid in ('', self.records.replace('4096', '8192'),
                            self.records.replace('sdb', 'sda'), self.records.replace('raw', 'qcow2'),
                            self.records.replace('/p/c', '/p/b'), self.records.replace('/dev/rbd/', '/mnt/')):
                with self.assertRaises(ValueError):
                    check(invalid)
            with self.assertRaises(ValueError):
                k.cutback_disks('vm', 'protect-other-1', self.records, 'local')

    def test_promoted_adapter_must_belong_to_generation(self):
        with patch.object(k, 'read_owner', return_value=({'generation': 'protect-vm-old'}, None)):
            with self.assertRaisesRegex(ValueError, 'generation'):
                k.cutback_disks('vm', 'protect-vm-now', self.records, 'promoted')

    def test_replaced_image_rejected_at_adapter_start(self):
        with patch.object(k, 'require_idle') as idle, patch.object(k, 'reuse_identity', return_value={'image': 'new'}):
            with self.assertRaisesRegex(ValueError, 'changed'):
                k.verify_reuse_target('/dev/rbd/p/b', {'image': 'old'})
            idle.assert_called_once_with('/dev/rbd/p/b')

    def test_active_writer_blocks_reuse(self):
        with patch.object(k, 'require_idle', side_effect=ValueError('busy')):
            with self.assertRaisesRegex(ValueError, 'busy'):
                k.cutback_disks('vm', 'protect-vm-1', self.records, 'idle')
