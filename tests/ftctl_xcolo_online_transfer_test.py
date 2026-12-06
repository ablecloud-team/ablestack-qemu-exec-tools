# SPDX-License-Identifier: Apache-2.0
import sys
import tempfile
import unittest
from pathlib import Path
from xml.etree import ElementTree as ET

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib' / 'ftctl'))

from xcolo_cutback import QEMU, incoming_definition
from xcolo_mirror import LiveMirrors
from xcolo_release import ReleaseError, frontend_drive


class Source:
    def __init__(self, error=None):
        self.calls = []
        self.active = {}
        self.error = error

    def qmp(self, command, **args):
        self.calls.append((command, args))
        if command == 'query-block-jobs':
            return [job for job in self.active.values() if job['status'] != 'concluded']
        if command == 'query-jobs':
            return list(self.active.values())
        if command == 'blockdev-mirror':
            name = args['job-id']
            self.active[name] = dict(device=name, id=name, ready=True, status='ready', **{'io-status': 'ok'})
        elif command == 'block-job-cancel':
            self.active[args['device']].update(status='concluded', error=self.error)
        elif command == 'job-dismiss':
            del self.active[args['id']]


class LiveMirrorTest(unittest.TestCase):
    def test_cutover_finishes_every_synchronous_mirror_before_dismissing(self):
        qmp = Source()
        mirrors = LiveMirrors(qmp)
        mirrors.start('a', 'source-a', 'target-a')
        mirrors.start('b', 'source-b', 'target-b')
        mirrors.wait_ready(1)
        mirrors.finish()
        writes = [(name, args) for name, args in qmp.calls if not name.startswith('query')]
        self.assertTrue(all(args['copy-mode'] == 'write-blocking' and not args['auto-dismiss'] for _, args in writes[:2]))
        self.assertEqual(writes[2:4], [('block-job-cancel', {'device': disk, 'force': False}) for disk in ('a', 'b')])
        self.assertEqual(writes[4:], [('job-dismiss', {'id': disk}) for disk in ('a', 'b')])

    def test_failed_mirror_cannot_authorize_cutover(self):
        qmp = Source('replica write error')
        mirrors = LiveMirrors(qmp)
        mirrors.start('root', 'source-fs', 'target-fs')
        with self.assertRaisesRegex(ReleaseError, 'reported an error'):
            mirrors.finish()
        self.assertNotIn(('job-dismiss', {'id': 'root'}), qmp.calls)
        mirrors.abort()
        self.assertFalse(qmp.active)


class CutbackDefinitionTest(unittest.TestCase):
    def test_only_the_managed_storage_alias_is_normalized(self):
        self.assertEqual(frontend_drive('ftctl-primary-parent-sda'), 'ftctl-colo-sda')
        self.assertEqual(frontend_drive('ftctl-colo-sdb'), 'ftctl-colo-sdb')
        self.assertEqual(frontend_drive('other-ftctl-primary-parent-sda'), 'other-ftctl-primary-parent-sda')

    def test_disks_keep_their_guest_device_and_return_to_the_registered_parent(self):
        domain = ET.fromstring('<domain><name>original</name><uuid>test-id</uuid></domain>')
        cmd = ET.SubElement(domain, f'{{{QEMU}}}commandline')
        args = [
            '-blockdev', 'driver=file,node-name=ftctl-primary-parent-sda-file,filename=/primary/root',
            '-blockdev', 'driver=qcow2,node-name=ftctl-primary-parent-sda,file=ftctl-primary-parent-sda-file',
            '-blockdev', 'driver=qcow2,node-name=ftctl-primary-active-sda',
            '-blockdev', 'driver=quorum,node-name=ftctl-colo-sda,children.0=ftctl-primary-active-sda',
            '-device', 'scsi-hd,id=root,drive=ftctl-colo-sda,serial=123',
            '-chardev', 'socket,id=mirror0',
            '-object', 'filter-mirror,id=m0',
            '-S',
        ]
        for value in args:
            ET.SubElement(cmd, f'{{{QEMU}}}arg', value=value)
        with tempfile.TemporaryDirectory() as temp:
            definition = Path(temp) / 'original.xml'
            ET.ElementTree(domain).write(definition)
            actual = ET.fromstring(incoming_definition(definition, 'original', 'test-id', {'sda'}))
            with self.assertRaises(ReleaseError):
                incoming_definition(definition, 'original', 'test-id', {'sda', 'sdb'})
        actual_args = [arg.get('value') for arg in actual.findall(f'{{{QEMU}}}commandline/{{{QEMU}}}arg')]
        self.assertEqual(actual_args, args[:4] + [
            '-device', 'scsi-hd,id=root,drive=ftctl-primary-parent-sda,serial=123', '-incoming', 'defer',
        ])


if __name__ == '__main__':
    unittest.main()
