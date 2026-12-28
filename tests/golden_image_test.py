# Copyright 2026 ABLECLOUD. Apache-2.0.
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from lib.golden.configure import apply, plan


class GoldenTests(unittest.TestCase):
    def test_sles_network_manager_lease(self):
        import subprocess
        for family, version in (("sles", "16.1"), ("sles", "15.7"), ("rhel", "10.3")):
            path = Path("/usr/local/sbin/ablestack-cloudstack-lease")
            script = plan(family, version, Path("/test"))[path][0]
            self.assertEqual("DOMAINNAME=" in script, family == "sles")
            if family != "sles":
                continue
            for domain, expected in (("example.internal", "example.internal"), ("", "localdomain"), ("bad/host", "localdomain")):
                with TemporaryDirectory() as tmp:
                    lease = Path(tmp) / "lease"
                    prefix = """ip(){ echo "default via 192.0.2.1 dev eth0"; }
nmcli(){ echo "DHCP4.OPTION[1]:dhcp_server_identifier = 192.0.2.1"; echo "DHCP4.OPTION[2]:domain_name = $1domain"; }
curl(){ :; }
""".replace("$1domain", domain)
                    body = script.replace("/run/systemd/netif/leases/ablestack-cloudstack", str(lease)).replace("/run/systemd/netif/leases", tmp)
                    subprocess.run(["bash", "-c", prefix + body], check=True)
                    self.assertEqual(lease.read_text().splitlines(), ["SERVER_ADDRESS=192.0.2.1", "DOMAINNAME=" + expected])

    def test_rhel_and_sles_configdrive_and_root_growth(self):
        for family, versions in (("rhel", ("8.10", "9.9", "10.3")), ("sles", ("15.7", "16.0", "16.1"))):
            for version in versions:
                files = plan(family, version, Path("/test"))
                cfg = files[Path("/etc/cloud/cloud.cfg.d/99-ablestack-golden.cfg")][0]
                self.assertIn("ConfigDrive", cfg)
                self.assertIn("resize_rootfs: true", cfg)
        for family, version in (("rhel", "7.9"), ("sles", "15.6"), ("opensuse-leap", "16.1")):
            with self.assertRaises(SystemExit):
                plan(family, version, Path("/test"))

    def test_supported_profiles(self):
        ubuntu = plan("ubuntu", "26.04", Path("/test"))
        rocky = plan("rocky", "10.3", Path("/test"))
        cfg = Path("/etc/cloud/cloud.cfg.d/99-ablestack-golden.cfg")
        self.assertIn("datasource_pkg_list", ubuntu[cfg][0])
        self.assertIn(Path("/test/ablestack_cloud/DataSourceCloudStack.py"), ubuntu)
        self.assertNotIn("datasource_pkg_list", rocky[cfg][0])
        self.assertIn(Path("/usr/local/sbin/ablestack-cloudstack-lease"), rocky)
        with self.assertRaises(SystemExit):
            plan("debian", "12", Path("/test"))

    def test_fedora_golden(self):
        for version in ("44", "45"):
            files = plan("fedora", version, Path("/test"))
            self.assertIn(Path("/etc/systemd/system/cloud-init-network.service.d/20-ablestack.conf"), files)
            self.assertIn(Path("/test/ablestack_cloud/DataSourceCloudStack.py"), files)
            self.assertIn(Path("/usr/local/bin/ablestack-cloudstack-lease"), files)
            self.assertIn("ExecStartPre=-/usr/local/bin/ablestack-cloudstack-lease",
                          files[Path("/etc/systemd/system/cloud-init-network.service.d/20-ablestack.conf")][0])
        with self.assertRaises(SystemExit):
            plan("fedora", "43", Path("/test"))

    def test_stream_uses_cell_dmi_and_networkmanager_lease(self):
        for version in ("9", "10"):
            files = plan("centos", version, Path("/test"))
            cfg = files[Path("/etc/cloud/cloud.cfg.d/99-ablestack-golden.cfg")][0]
            self.assertIn("datasource_pkg_list: [ ablestack_cloud ]", cfg)
            self.assertIn("ConfigDrive, NoCloud, CloudStack", cfg)
            module = files[Path("/test/ablestack_cloud/DataSourceCloudStack.py")][0]
            self.assertIn("ABLESTACK CELL Hypervisor", module)
            self.assertIn(Path("/usr/local/sbin/ablestack-cloudstack-lease"), files)
        with self.assertRaises(SystemExit):
            plan("centos", "8", Path("/test"))

    def test_debian_native_network_stage(self):
        files = plan("debian", "13", Path("/test"))
        policy = Path("/etc/cloud/ds-identify.cfg")
        cfg = Path("/etc/cloud/cloud.cfg.d/99-ablestack-golden.cfg")
        self.assertEqual(set(files), {policy, cfg})
        self.assertEqual(files[policy], ("policy: enabled\n", 0o644))
        for setting in ("NoCloud, CloudStack", "max_wait: 35", "timeout: 5",
                        "resize_rootfs: true", "ssh_pwauth: false", "growpart:"):
            self.assertIn(setting, files[cfg][0])
        with TemporaryDirectory() as root:
            targets = {Path(root) / path.name: data for path, data in files.items()}
            apply(targets)
            apply(targets)
            for path, (data, mode) in targets.items():
                self.assertEqual(path.read_text(), data)
                self.assertEqual(path.stat().st_mode & 0o777, mode)

    def test_repeat_and_refuse_conflicts(self):
        with TemporaryDirectory() as root:
            a, b = Path(root, "a"), Path(root, "b")
            files = {a: ("managed", 0o644), b: ("managed", 0o644)}
            b.write_text("admin")
            with self.assertRaises(SystemExit):
                apply(files)
            self.assertFalse(a.exists())
            self.assertEqual("admin", b.read_text())
            b.unlink()
            b.symlink_to(a)
            with self.assertRaises(SystemExit):
                apply(files)
            b.unlink()
            apply(files)
            apply(files)
            self.assertEqual("managed", a.read_text())
