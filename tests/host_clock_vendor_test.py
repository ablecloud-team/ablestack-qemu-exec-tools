# Copyright 2026 ABLECLOUD. Apache-2.0.
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest


class VendorClockTest(unittest.TestCase):
    def test_override_and_restore(self):
        source = (Path(__file__).resolve().parents[1] / "lib/golden/host-clock.sh").read_text()
        with TemporaryDirectory() as root:
            base = Path(root)
            local = base / "etc/chrony.conf"
            vendor = base / "usr/etc/chrony.conf"
            for file in (vendor, local, base / "usr/local/sbin/helper", base / "var/lib/file", base / "var/log/file"):
                file.parent.mkdir(parents=True, exist_ok=True)
            vendor.write_text("vendor defaults")
            (base / "etc/os-release").write_text('ID="sles"\n')
            import re
            script = re.sub(r'(?<![\w/])/(usr|etc|dev|var)/', root + r'/\1/', source)
            script = script.replace(root + '/dev/null', '/dev/null')
            script = script.replace('[[ $EUID == 0 ]]', 'true')
            script = script.replace('probe\ninstall -d', 'true\ninstall -d')
            shell = base / "clock"
            shell.write_text(script.replace('set -euo pipefail', """set -euo pipefail
systemctl(){ [[ $1 != is-active || $2 != -q ]]; }
restorecon(){ :; }
chronyd(){ :; }
chronyc(){ echo '#* KVM '; }
"""))

            def run(action, success=True):
                result = subprocess.run(["bash", str(shell), action], capture_output=True)
                self.assertEqual(result.returncode == 0, success, result.stderr)

            for original in (None, "admin settings"):
                if original:
                    local.write_text(original)
                run("enable-step")
                run("enable-step")
                self.assertIn("refclock PHC", local.read_text())
                run("restore")
                self.assertEqual(local.read_text() if local.exists() else None, original)
                self.assertEqual(vendor.read_text(), "vendor defaults")
            local.unlink()
            local.symlink_to(vendor)
            run("enable-step", False)
            self.assertEqual(vendor.read_text(), "vendor defaults")
