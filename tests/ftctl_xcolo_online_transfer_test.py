# SPDX-License-Identifier: Apache-2.0
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch
from xml.etree import ElementTree as ET

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib' / 'ftctl'))

from xcolo_cutback import QEMU, incoming_definition, transfer
from xcolo_live import bound_compare_wait, migrate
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
    def test_per_disk_stall(self):
        source = Source()
        mirrors = LiveMirrors(source)
        mirrors.start('a', 'a1', 'a2')
        mirrors.start('b', 'b1', 'b2')
        source.active['a'].update(ready=False, offset=1)
        source.active['b'].update(ready=False, offset=1)
        def poll(probe, message, timeout):
            self.assertEqual(timeout, 7200)
            self.assertFalse(probe())
            clock.return_value = 101
            source.active['b']['offset'] = 2
            with self.assertRaisesRegex(ReleaseError, 'a: online disk mirror stalled'):
                probe()
        with patch('xcolo_mirror.time.monotonic', return_value=0) as clock, patch('xcolo_mirror.wait_for', poll):
            mirrors.wait_ready(100)

    def test_cutover_flushes_every_background_mirror_before_dismissing(self):
        qmp = Source()
        mirrors = LiveMirrors(qmp)
        mirrors.start('a', 'source-a', 'target-a')
        mirrors.start('b', 'source-b', 'target-b')
        mirrors.wait_ready(1)
        mirrors.finish()
        writes = [(name, args) for name, args in qmp.calls if not name.startswith('query')]
        self.assertTrue(all(args['copy-mode'] == 'background' and not args['auto-dismiss'] for _, args in writes[:2]))
        self.assertTrue(all(args["sync"] == "full" and not args.get("target-is-zero") for _, args in writes[:2]))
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


class ResumeMonitor(Source):
    def __init__(self, error=None):
        super().__init__(error)
        self.settings = {"compare_timeout": 3000, "expired_scan_cycle": 20}
        self.migration = "none"
        self.connected = set()

    def graph(self):
        return SimpleNamespace(children=lambda parent, edge: set(self.connected))

    def qmp(self, command, **args):
        result = super().qmp(command, **args)
        if command == 'query-chardev':
            return [dict(label=n, filename='tcp:left<->right') for n in ('mirror0', 'compare1')]
        if command == 'qom-list':
            return [{"name": name} for name in self.settings]
        if command == 'qom-get':
            return self.settings[args['property']]
        if command == 'qom-set' and args['path'] == '/objects/comp0':
            self.settings[args['property']] = args['value']
        if command == 'query-named-block-nodes':
            return [{'node-name': 'replica', 'drv': 'nbd'}]
        if command == 'query-migrate-parameters':
            return {'downtime-limit': 300}
        if command == 'migrate':
            self.migration = 'pre-switchover'
        if command == 'migrate-continue':
            self.migration = 'colo'
        if command == 'migrate_cancel':
            self.migration = 'cancelled'
        if command == 'query-migrate':
            return {'status': self.migration}
        if command == 'query-status':
            return {'running': self.migration != 'pre-switchover'}
        if command == 'x-blockdev-change':
            assert self.migration == 'pre-switchover'
            self.connected.add(args['node'])
        return result


class ResumeCutoverTest(unittest.TestCase):
    def test_compare_bound_preserves_stricter_scan_setting(self):
        monitor = ResumeMonitor()
        bound_compare_wait(monitor)
        self.assertEqual(monitor.settings, {'compare_timeout': 180, 'expired_scan_cycle': 20})

    @patch('xcolo_live.verify_roots')
    @patch('xcolo_live.trusted_disks')
    def test_precopy_keeps_replica_detached_until_mirror_final_flush(self, trusted, verify):
        disk = SimpleNamespace(target='sda', colo='quorum', nbd='replica')
        trusted.return_value = [disk], {'definition': 'definition'}
        monitor = ResumeMonitor()
        migrate(SimpleNamespace(migration_uri='tcp:peer:9200'), monitor)
        commands = [command for command, _ in monitor.calls]
        chain = ['blockdev-mirror', 'migrate', 'block-job-cancel', 'job-dismiss',
                 'x-blockdev-change', 'migrate-continue']
        self.assertEqual([command for command in commands if command in chain], chain)
        self.assertEqual(monitor.connected, {'replica'})

    @patch('xcolo_live.verify_roots')
    @patch('xcolo_live.trusted_disks')
    def test_replica_flush_failure_cancels_precopy_without_attaching(self, trusted, verify):
        disk = SimpleNamespace(target='sda', colo='quorum', nbd='replica')
        trusted.return_value = [disk], {'definition': 'definition'}
        monitor = ResumeMonitor('replica flush error')
        with self.assertRaisesRegex(ReleaseError, 'reported an error'):
            migrate(SimpleNamespace(migration_uri='tcp:peer:9200'), monitor)
        self.assertEqual(monitor.migration, 'cancelled')
        self.assertFalse(monitor.connected or monitor.active)


    @patch('xcolo_live.verify_roots')
    @patch('xcolo_live.trusted_disks')
    def test_disconnected_peer_cannot_release_barrier(self, trusted, verify):
        disk = SimpleNamespace(target='sda', colo='quorum', nbd='replica')
        trusted.return_value = [disk], {'definition': 'definition'}
        monitor = ResumeMonitor()
        real = monitor.qmp
        def disconnected(command, **args):
            if command == 'query-chardev':
                return [dict(label='mirror0', filename='disconnected:tcp:left<->right')]
            return real(command, **args)
        monitor.qmp = disconnected
        with self.assertRaisesRegex(ReleaseError, 'not connected'):
            migrate(SimpleNamespace(migration_uri='tcp:peer:9200'), monitor)
        self.assertEqual(monitor.migration, 'cancelled')
        self.assertFalse(monitor.connected or monitor.active)
        self.assertNotIn('migrate-continue', [name for name, _ in monitor.calls])


class CutbackDefinitionTest(unittest.TestCase):
    @patch('xcolo_cutback.storage_nodes', return_value={'sda': 'root'})
    @patch('xcolo_cutback.LiveMirrors')
    def test_reverse_copy_interruption_preserves_promoted_writer(self, mirrors, nodes):
        promoted, receiver = Mock(), Mock()
        receiver.name = 'passive-original'
        receiver.active.side_effect = [True, False]
        receiver.qmp.return_value = {'running': False}
        promoted.qmp.return_value = {'running': True, 'status': 'running'}
        mirrors.return_value.wait_ready.side_effect = ReleaseError('reverse copy interrupted')
        with self.assertRaisesRegex(ReleaseError, 'reverse copy interrupted'):
            transfer(promoted, receiver, [], '192.0.2.10', 11000, 11001, 5)
        mirrors.return_value.abort.assert_called_once()
        receiver.virsh.assert_called_once_with('destroy', receiver.name)
        receiver.qmp.assert_any_call('nbd-server-stop')
        promoted.qmp.assert_any_call('blockdev-del', **{'node-name': 'ftctl-cutback-sda-nbd'})
        promoted.virsh.assert_not_called()
        self.assertNotIn('migrate', [c.args[0] for c in promoted.qmp.call_args_list])
        self.assertNotIn('cont', [c.args[0] for c in receiver.qmp.call_args_list])

    def test_cutback_reports_the_bound_port(self):
        from unittest.mock import Mock
        from xcolo_cutback import reserve_incoming_migration

        destination = Mock()
        destination.qmp.side_effect = [{}, {"socket-address": [
            {"type": "inet", "host": "192.0.2.10", "port": "35473", "ipv4": True}
        ]}]
        self.assertEqual(reserve_incoming_migration(destination, "192.0.2.10"), 35473)
        destination.qmp.assert_any_call("migrate-incoming", uri="tcp:192.0.2.10:0")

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
            '-object', 'filter-buffer,id=ftctl-ingress,interval=600000000',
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


class CutbackProbeTest(unittest.TestCase):
    @patch("xcolo_live.verify_roots")
    @patch("xcolo_live.trusted_disks")
    def test_lost_ack_requires_complete_unattached_graph(self, trusted, verify):
        from xcolo_live import verify_cutback_attach
        guest = Mock()
        receipt = {"live_cutback": True, "definition": "xml"}
        trusted.return_value = ([SimpleNamespace(colo=name) for name in ("sda", "sdb")], receipt)
        answers = {"query-status": {"status": "paused"}, "query-colo-status": {"mode": "none"},
                   "query-block-jobs": [], "query-jobs": [], "query-block-exports": []}
        guest.qmp.side_effect = answers.__getitem__
        graph = guest.graph.return_value
        graph.children.return_value = set()
        graph.roots = {"sda", "sdb"}
        verify_cutback_attach(None, guest)
        verify.assert_called_once()
        graph.roots.remove("sdb")
        with self.assertRaises(ReleaseError):
            verify_cutback_attach(None, guest)
        graph.roots.add("sdb")
        graph.children.return_value = {"nbd"}
        with self.assertRaises(ReleaseError):
            verify_cutback_attach(None, guest)
        graph.children.return_value = set()
        answers["query-block-exports"] = [{}]
        with self.assertRaises(ReleaseError):
            verify_cutback_attach(None, guest)
        answers["query-block-exports"] = []
        receipt["live_cutback"] = False
        with self.assertRaises(ReleaseError):
            verify_cutback_attach(None, guest)
