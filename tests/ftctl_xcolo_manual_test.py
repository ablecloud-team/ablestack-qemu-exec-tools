# SPDX-License-Identifier: Apache-2.0
import json
import subprocess
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import uuid

LIB = Path(__file__).resolve().parents[1] / 'lib' / 'ftctl'
sys.path.insert(0, str(LIB))
import xcolo_incident as incident
import xcolo_manual as manual


class ManualFence(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.root = Path(d.name)
        self.vm, self.peer, self.gen = 'origin', 'standby', 'protect-origin-123'
        self.identity = str(uuid.uuid4())
        self.host = str(uuid.uuid4())
        self.xml = self.root / 'primary.xml'
        self.xml.write_text(f'<domain><name>origin</name><uuid>{self.identity}</uuid></domain>')
        for item in (patch.object(incident, 'STATE', self.root), patch.object(incident, 'HOOK', LIB),
                     patch.object(incident, 'virsh', return_value=type('Stopped', (), {'stdout': '', 'returncode': 0}))):
            item.start()
            self.addCleanup(item.stop)
        incident.write_record(incident.state_path(self.vm), dict(
            host_uuid=self.host, vm_uuid=self.identity, generation=self.gen, boot_id=incident.boot_id()))

    def make_request(self):
        return manual.prepare(self.vm, self.peer, self.gen, self.xml)

    def check(self, r):
        manual.verify(self.vm, self.peer, self.gen, self.identity, r,
                      incident.read_record(incident.state_path(self.vm)))

    def test_no_running_source_and_retry_keeps_identity(self):
        with patch.object(incident, 'virsh', return_value=type('Running', (), {'stdout': 'origin', 'returncode': 0})):
            with self.assertRaisesRegex(ValueError, 'stop_unconfirmed'):
                self.make_request()
        self.assertFalse(incident.read_record(incident.state_path(self.vm)).get('fenced'))
        request = self.make_request()
        self.assertEqual(self.make_request()['operation_id'], request['operation_id'])
        self.assertEqual(incident.hook(self.vm, 'prepare', 'begin', '-'), 1)
        self.assertEqual(request['fence']['method'], 'manual_block')
        with self.assertRaisesRegex(ValueError, 'promotion_unconfirmed'):
            self.check(request)
        request.update(promotion_state='promoted', secondary_process={'uuid': self.identity})
        self.check(request)
        incident.cutback('allow-cutback', self.vm, self.gen)
        self.assertEqual(incident.hook(self.vm, 'prepare', 'begin', '-'), 0)
        incident.cutback('revoke-cutback', self.vm, self.gen)
        self.assertEqual(incident.hook(self.vm, 'prepare', 'begin', '-'), 1)

    def test_mismatched_promotion_or_generation_does_not_allow_a_writer(self):
        request = self.make_request()
        request.update(promotion_state='promoted', secondary_process={'uuid': self.identity})
        for field in ('operation_id', 'source_vm', 'secondary_vm', 'generation', 'secondary_uuid',
                      'source_host_uuid', 'promotion_state'):
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.check({**request, field: 'other'})
        with self.assertRaisesRegex(ValueError, 'fence_mismatch'):
            self.check({**request, 'fence': {**request['fence'], 'fence_id': 'old'}})
        with self.assertRaises(ValueError):
            self.check({})
        self.assertEqual(incident.hook(self.vm, 'start', 'begin', '-'), 1)
        self.assertNotIn('cutback_until', json.loads(incident.state_path(self.vm).read_text()))

    def test_installed_peer_identity_import(self):
        source = (LIB / 'xcolo_promotion.sh').read_text()
        helper = source.split("<<'PYTHON'", 1)[1].split('\nPYTHON', 1)[0]
        code = helper.split('print(json.dumps(process_identity', 1)[0]
        subprocess.run([sys.executable, '-B', '-c', code + '\nassert Domain and process_identity'],
                       cwd=LIB, check=True)

    def test_unrelated_fence_not_overwritten(self):
        path = incident.state_path(self.vm)
        old = {**incident.read_record(path), 'fenced': True, 'fence_id': 'another'}
        incident.write_record(path, old)
        with self.assertRaisesRegex(ValueError, 'another_fence'):
            self.make_request()
        self.assertEqual(old, incident.read_record(path))
