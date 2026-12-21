import sys
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib' / 'ftctl'))
import xcolo_settlement as recovery
from xcolo_release import ReleaseError


class RecoveryTest(unittest.TestCase):
    def test_copy(self):
        with TemporaryDirectory() as tmp:
            one, two = Path(tmp)/'active', Path(tmp)/'saved'
            for path in (one, two):
                with path.open('wb') as f:
                    f.seek(1 << 30)
                    f.write(b'x')
            recovery.verify_copy(one, two)
            with two.open('r+b') as f:
                f.write(b'y')
            with self.assertRaises(ReleaseError):
                recovery.verify_copy(one, two)
            with self.assertRaises(ReleaseError):
                recovery.verify_copy(one, one)

    @patch.object(recovery, 'directory')
    @patch.object(recovery, 'trusted_request')
    @patch.object(recovery, 'inspect')
    def test_stale_approval(self, check, trusted, directory):
        gen = 'protect-vm-20261222000000-12345678'
        review = dict(vm='vm', generation=gen, resolved=True, evidence='checked', recovered_files={'file': [1]})
        with patch.object(recovery, 'facts', return_value=[1]):
            for field in ('process', 'generation', 'members', 'plan'):
                check.return_value = {field: 'changed'}
                trusted.side_effect = [review, {field: 'approved'}]
                with self.assertRaises(ReleaseError):
                    recovery.main('verify', 'vm', gen, '/run', '/xml')
            for key, value in [('generation', 'old'), ('resolved', False), ('recovered_files', {})]:
                trusted.side_effect = [dict(review, **{key: value})]
                with self.assertRaises(ReleaseError):
                    recovery.main('verify', 'vm', gen, '/run', '/xml')
