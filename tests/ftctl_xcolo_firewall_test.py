# SPDX-License-Identifier: Apache-2.0
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

BASE = Path(__file__).resolve().parents[1] / "lib" / "ftctl"
sys.path.insert(0, str(BASE))
import xcolo_firewall as fw


class FirewallTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.rules = set()
        self.ports = ""
        self.info = "ports: 9003/tcp 9004/tcp 10809-10872/tcp"
        self.owner = ["primary-vm", "primary"]
        for mock in (patch.object(fw, "ROOT", self.root), patch.object(fw, "run", self.command)):
            mock.start()
            self.addCleanup(mock.stop)
        self.listeners = [fw.listener("192.0.2.2", "192.0.2.1", port) for port in (9103, 9104)]

    def command(self, tool, *args, **kwargs):
        flag = args[-1]
        if tool == "ip":
            return json.dumps([dict(dev="bond0", prefsrc="192.0.2.1",
                                    type="local" if flag == "192.0.2.1" else "unicast")])
        if flag == "--get-active-zones":
            return "public\n  interfaces: eth0\nstorage\n  interfaces: bond0\nbackup\n  sources: 198.51.100.0/24"
        if flag == "--list-services":
            return fw.SERVICE
        if flag.startswith("--info-service="):
            return self.info
        if flag == "--list-ports":
            return self.ports
        self.assertEqual("--zone=storage", args[0])
        action, rule = flag.split("=", 1)
        if action == "--query-rich-rule":
            return "yes" if rule in self.rules else "no"
        if action == "--add-rich-rule":
            self.rules.add(rule)
        elif action == "--remove-rich-rule":
            self.rules.remove(rule)
        else:
            self.fail(flag)

    def test_old_active_service_missing_auto_ports(self):
        self.assertEqual(2, fw.reconcile(self.owner, self.listeners))
        self.assertEqual(2, len(self.rules))
        for rule in self.rules:
            self.assertIn('source address="192.0.2.2/32" destination address="192.0.2.1/32"', rule)
        fw.reconcile(self.owner, self.listeners)
        self.rules.clear()  # unrelated firewalld reload between stages
        self.assertEqual(2, fw.reconcile(self.owner, self.listeners))
        self.assertEqual(2, len(self.rules))
        fw.reconcile(self.owner, [])
        self.assertFalse(self.rules)

    def test_runtime_ranges_and_custom_migration(self):
        self.info += " 9100-9259/tcp 11809-11824/tcp"
        self.ports = "9400/udp"
        endpoints = [fw.listener("192.0.2.2", "192.0.2.1", p) for p in (11809, 9400)]
        self.assertEqual(1, fw.reconcile(self.owner, endpoints))
        self.assertIn('port="9400"', next(iter(self.rules)))
        self.ports = "9399-9401/tcp"
        self.assertEqual(0, fw.reconcile(self.owner, endpoints))
        self.assertFalse(self.rules)

    def test_external_rules_are_never_owned(self):
        self.rules.add(self.listeners[0][1])
        self.assertEqual(1, fw.reconcile(self.owner, self.listeners))
        fw.reconcile(self.owner, [])
        self.assertEqual({self.listeners[0][1]}, self.rules)

    def test_concurrent_owners_cannot_revoke_other_rules(self):
        other = ["other", "primary"]
        fw.reconcile(self.owner, self.listeners)
        with self.assertRaises(RuntimeError):
            fw.reconcile(other, self.listeners)
        fw.reconcile(other, [])
        self.assertEqual(2, len(self.rules))

    def test_partial_failure_can_be_released(self):
        with patch.object(fw, "present", side_effect=[False, True, False, False]):
            with self.assertRaises(RuntimeError):
                fw.reconcile(self.owner, self.listeners)
        fw.reconcile(self.owner, [])
        self.assertFalse(self.rules)

    def test_zone_and_source(self):
        self.assertEqual("192.0.2.1", fw.source("192.0.2.2"))
        self.assertEqual("backup", fw.zone_for("198.51.100.3"))
        self.assertEqual("storage", fw.zone_for("192.0.2.2"))

    def test_invalid_listeners(self):
        for ip, number in (("127.0.0.1", 9103), ("0.0.0.0", 9103), ("192.0.2.6", 9103),
                           ("192.0.2.1", 22), ("192.0.2.1", 65536), ("192.0.2.1", "90;00")):
            with self.assertRaises(ValueError):
                fw.listener("192.0.2.2", ip, number)

    def test_pair_orchestration(self):
        script = r'''
set -eu
source "$1/xcolo.sh"
FTCTL_PROFILE_XCOLO_NBD_ENDPOINT=tcp:192.0.2.2:11809
FTCTL_PROFILE_XCOLO_MIGRATE_URI=tcp:192.0.2.3:9400
FTCTL_XCOLO_MIRROR_PORT=9103
FTCTL_XCOLO_COMPARE_PORT=9104
ftctl_xcolo_primary_listen_host() { echo 192.0.2.1; }
ftctl_state_get() { echo yes; }
ftctl_state_set() { :; }
ftctl_log_event() { :; }
ftctl_xcolo_firewall_call() {
  echo "$*" >> "$trace"
  if [[ "$1" == sources ]]; then echo '192.0.2.4 192.0.2.5'; return; fi
  if [[ "$1 $3" == 'ensure secondary' && "$fail" == yes ]]; then return 1; fi
  echo active:2
}
convert() { echo convert >> "$trace"; }
trace="$2"
fail=yes
if ftctl_xcolo_with_firewall vm convert; then exit 1; fi
fail=no
ftctl_xcolo_with_firewall vm convert
ftctl_xcolo_release_firewall vm
'''
        trace = self.root / "trace"
        subprocess.run(["bash", "-c", script, "_", BASE, trace], check=True)
        lines = trace.read_text().splitlines()
        self.assertIn("ensure vm primary 192.0.2.4 192.0.2.1 9103 192.0.2.5 192.0.2.1 9104", lines)
        self.assertIn("ensure vm secondary 192.0.2.4 192.0.2.2 11809 192.0.2.5 192.0.2.3 9400", lines)
        self.assertEqual(1, lines.count("convert"))
        for role in ("primary", "secondary", "seed"):
            event = "release vm " + role
            self.assertEqual(2, lines.count(event))
            self.assertLess(lines.index(event), lines.index("convert"))


if __name__ == "__main__":
    unittest.main()
