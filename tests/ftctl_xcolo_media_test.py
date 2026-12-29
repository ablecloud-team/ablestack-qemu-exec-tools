# SPDX-License-Identifier: Apache-2.0
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib/ftctl'))
import xcolo_media as m


class MediaTest(unittest.TestCase):
    vm = 'i-2-9-VM'
    root = '/mnt/00112233-4455-6677-8899-aabbccddeeff'
    path = root + '/' + vm + '.iso'

    def test_only_exact_mold_path_is_recoverable(self):
        self.assertEqual(m.source_for(self.vm, self.path), self.root)
        for path in ('/tmp/' + self.vm + '.iso', self.path + '.old',
                     self.root + '/i-2-8-VM.iso', self.root + '/../' + self.vm + '.iso'):
            self.assertIsNone(m.source_for(self.vm, path))

    def test_reject_untrusted_export(self):
        for source in ['server:/data', 'server:/../configdrive', '-o foo:/a/configdrive']:
            with self.assertRaises(ValueError):
                m.parsed_source(source)

    def test_reject_replacement_iso(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / (self.vm + '.iso')
            path.write_bytes(b'old')
            record = m.inspect(self.vm, [str(path)])
            path.write_bytes(b'new')
            with self.assertRaisesRegex(ValueError, 'mismatch'):
                m.verify(self.vm, record)

    @patch.object(m.subprocess, 'check_output', return_value=b'<domain id="1"><uuid>other</uuid></domain>')
    def test_mismatched_live_peer(self, _):
        with self.assertRaisesRegex(ValueError, 'identity'):
            m.attest(self.vm, '["i-2-10-VM", "current", []]')

    @patch.object(m, 'mounted', return_value=None)
    @patch('builtins.open', unittest.mock.mock_open(read_data='host=192.0.2.11@static'))
    @patch.object(m.subprocess, 'run')
    def test_never_create_pool_for_unapproved_host(self, cmd, _):
        with self.assertRaisesRegex(ValueError, 'unapproved'):
            m.recover_pool(self.vm, self.path, '192.0.2.22:/secondary/configdrive')
        cmd.assert_not_called()

    @patch.object(m, 'mounted', return_value='192.0.2.99:/other/configdrive')
    @patch('builtins.open', unittest.mock.mock_open(read_data='host=192.0.2.11@static'))
    @patch.object(m.fcntl, 'flock')
    @patch.object(m.subprocess, 'run')
    def test_different_existing_pool_is_never_replaced(self, cmd, *unused):
        with self.assertRaisesRegex(ValueError, 'mount_mismatch'):
            m.recover_pool(self.vm, self.path, '192.0.2.11:/secondary/configdrive')
        cmd.assert_not_called()

    @patch.object(m, 'mounted', side_effect=[None, None, '192.0.2.11:/secondary/configdrive'])
    @patch('builtins.open', unittest.mock.mock_open(read_data='host=192.0.2.11@static'))
    @patch.object(m.fcntl, 'flock')
    @patch.object(m.os.path, 'lexists', return_value=False)
    @patch.object(m, 'verify_pool')
    @patch.object(m.subprocess, 'run')
    def test_missing_pool_reopened_once_then_verified(self, cmd, verify, *unused):
        m.recover_pool(self.vm, self.path, '192.0.2.11:/secondary/configdrive')
        cmd.assert_called_once()
        self.assertIn('pool-create', cmd.call_args.args[0])
        root = m.ET.fromstring(cmd.call_args.kwargs['input'])
        self.assertEqual(root.findtext('target/path'), self.root)
        self.assertEqual(root.find('source/dir').get('path'), '/secondary/configdrive')
        verify.assert_called_once_with(self.root, '192.0.2.11:/secondary/configdrive')
