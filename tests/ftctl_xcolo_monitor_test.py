# SPDX-License-Identifier: Apache-2.0
import concurrent.futures
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

LIB = Path(__file__).resolve().parents[1] / 'lib' / 'ftctl'
sys.path.insert(0, str(LIB))
import xcolo_monitor as monitor


LEGACY = b'qemu-kvm: filter mirror send failed(Operation not permitted)\n'
UPDATED = b'qemu-kvm: filter mirror send failed(Transport endpoint is not connected) errno=107\n'


class Cursor(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.cursor = Path(temp.name, 'state.mirror')
        self.log = Path(temp.name, 'test.log')
        self.log.write_bytes(LEGACY)
        self.scan('begin')

    def scan(self, phase='check'):
        return monitor.scan(self.cursor, self.log, 'protect-test-1', phase)

    def append(self, block):
        with self.log.open('ab') as stream:
            stream.write(block)

    def test_before_attach_and_later_error(self):
        self.append(LEGACY)
        self.assertEqual(self.scan('arm')['failure'], '')
        for _ in range(5):
            self.assertEqual(self.scan()['counts'], {})
        self.append(LEGACY)
        self.assertEqual(self.scan()['total'], 2)
        self.assertEqual(self.scan('transfer')['failure'], 'legacy_eperm_ambiguous')
        self.assertEqual(self.scan('begin')['total'], 0)

    def test_partial_rotation_truncate_and_more_than_500_lines(self):
        self.scan('arm')
        self.append(UPDATED[:21])
        self.assertFalse(self.scan()['counts'])
        self.append(UPDATED[21:] + b'other\n' * 900 + LEGACY)
        self.assertEqual(self.scan()['counts'], {'legacy_eperm_ambiguous': 1, 'errno_107': 1})
        self.log.rename(self.log.with_suffix('.log.1'))
        self.log.write_bytes(UPDATED * 2)
        self.assertEqual(self.scan()['counts'], {'errno_107': 2})
        self.log.write_bytes(LEGACY)
        self.assertEqual(self.scan()['total'], 5)

    def test_concurrent_poll_and_new_generation(self):
        self.scan('arm')
        self.append(LEGACY)
        with concurrent.futures.ThreadPoolExecutor(6) as pool:
            results = list(pool.map(lambda _: self.scan(), range(10)))
        self.assertEqual(sum(sum(r['counts'].values()) for r in results), 1)
        with self.assertRaises(ValueError):
            monitor.scan(self.cursor, self.log, 'protect-test-2', 'check')
        monitor.scan(self.cursor, self.log, 'protect-test-2', 'begin')
        self.assertFalse(monitor.scan(self.cursor, self.log, 'protect-test-2', 'arm')['counts'])

    def test_missing_log_and_unreadable_cursor_do_not_advance(self):
        saved = self.cursor.read_bytes()
        self.log.unlink()
        with self.assertRaises(FileNotFoundError):
            self.scan()
        self.assertEqual(saved, self.cursor.read_bytes())
        self.cursor.write_text('corrupt')
        with self.assertRaises(ValueError):
            self.scan()

    def test_socket_disconnection_is_not_idle(self):
        with patch.object(monitor.subprocess, 'run') as run:
            run.return_value.stdout = '0 0 127.0.0.1:9103 127.0.0.1:33434\n'
            self.assertEqual(monitor.socket_counters(9103, 9104), -1)
            run.return_value.stdout += '0 0 127.0.0.1:9104 127.0.0.1:33435\n'
            self.assertEqual(monitor.socket_counters(9103, 9104), 0)

    def shell(self, body):
        setup = """
set -eu
cd "$1"
source ./state.sh
source ./xcolo_monitor.sh
FTCTL_STATE_DIR="$2"
touch "$2/test.state"
ftctl_xcolo_primary_qemu_log_path() { echo "$FTCTL_STATE_DIR/test.log"; }
ftctl_log_event() { echo "$2 $3 $6"; }
ftctl_state_set test xcolo_overlay_generation=protect-test
"""
        return subprocess.run(['bash', '-c', setup + body, '_', str(LIB), str(self.log.parent)],
                              capture_output=True, text=True, check=True).stdout

    def test_shell_gates_notices_and_read_failure(self):
        out = self.shell("""
ftctl_xcolo_mirror_scan test begin
echo 'filter mirror send failed(Operation not permitted)' >>"$FTCTL_STATE_DIR/test.log"
ftctl_xcolo_assert_no_premigrate_filter_mirror_send test after_channel_attach
for i in {1..5}; do ftctl_xcolo_assert_no_premigrate_filter_mirror_send test health; done
echo 'filter mirror send failed(Input/output error) errno=5' >>"$FTCTL_STATE_DIR/test.log"
if ftctl_xcolo_assert_no_premigrate_filter_mirror_send test transfer; then exit 31; fi
mv "$FTCTL_STATE_DIR/test.log" "$FTCTL_STATE_DIR/old"
if ftctl_xcolo_assert_no_premigrate_filter_mirror_send test transfer; then exit 32; fi
""")
        self.assertEqual(out.count('xcolo.primary_protocol_log_notice warn'), 2)
        self.assertIn('xcolo_filter_mirror_send_before_migrate', out)
        self.assertIn('xcolo_mirror_check_unavailable', out)

    def test_degrade_once_recover_only_after_ack_and_roles(self):
        out = self.shell("""
FTCTL_PROFILE_PRIMARY_URI=local
FTCTL_PROFILE_SECONDARY_URI=remote
ftctl_xcolo_secondary_domain_name() { echo peer; }
ftctl_xcolo_qom_get_property() { printf -v "$5" on; }
ftctl_xcolo_query_colo_mode() { if [[ $1 == local ]];then printf -v "$3" primary;else printf -v "$3" secondary;fi; }
ftctl_xcolo_primary_channels_ready() { return 0; }
for n in -1 -1 0 0; do
  if ftctl_xcolo_monitor_delivery test gen none "$n"; then exit 33; fi
done
ftctl_xcolo_monitor_delivery test gen none 12
""")
        self.assertEqual(out.count('xcolo.mirror_degraded warn'), 1)
        self.assertEqual(out.count('xcolo.mirror_recovered ok'), 1)

    def test_delayed_peer_never_flushes_or_resumes(self):
        out = self.shell("""
ftctl_xcolo_using_live_reprotection() { return 1; }
ftctl_xcolo_primary_channels_ready() { return 1; }
ftctl_xcolo_qmp_require_ok() { echo unexpected-qmp; return 1; }
echo 'filter-buffer,id=ftctl-ingress,netdev=hostnet0' >"$FTCTL_STATE_DIR/start.xml"
ftctl_state_set test "primary_xml_generated=$FTCTL_STATE_DIR/start.xml"
if ftctl_xcolo_open_ingress test; then exit 40; fi
ftctl_state_get test last_error
""")
        self.assertIn('xcolo_ingress_not_ready', out)
        self.assertNotIn('unexpected-qmp', out)

    def test_monitor_defers_recovery_on_idle_or_role_mismatch(self):
        out = self.shell("""
FTCTL_PROFILE_PRIMARY_URI=local
FTCTL_PROFILE_SECONDARY_URI=remote
ftctl_xcolo_qom_get_property() { printf -v "$5" on; }
ftctl_xcolo_secondary_domain_name() { echo peer; }
ftctl_xcolo_query_colo_mode() { printf -v "$3" none; }
ftctl_xcolo_primary_channels_ready() { return 0; }
ftctl_xcolo_monitor_delivery test gen none 0
ftctl_xcolo_monitor_delivery test gen none 0
if ftctl_xcolo_monitor_delivery test gen errno_32 0; then exit 41; fi
if ftctl_xcolo_monitor_delivery test gen none 0; then exit 42; fi
if ftctl_xcolo_monitor_delivery test gen none 13; then exit 43; fi
ftctl_state_get test xcolo_mirror_health
""")
        self.assertEqual(out.count('xcolo.mirror_degraded warn'), 1)
        self.assertNotIn('xcolo.mirror_recovered', out)
        self.assertTrue(out.rstrip().endswith('degraded'))

    def test_timeout_never_authorizes_transfer(self):
        out = self.shell("""
timeout() { return 124; }
if ftctl_xcolo_assert_no_premigrate_filter_mirror_send test transfer; then exit 44; fi
ftctl_state_get test last_error
""")
        self.assertIn('log_check_unavailable', out)
        self.assertIn('xcolo_mirror_check_unavailable', out)
        self.assertNotIn('premigrate_filter_mirror_send ok', out)
