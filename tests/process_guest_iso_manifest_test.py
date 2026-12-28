# Copyright 2026 ABLECLOUD. Apache-2.0.
import tempfile
import unittest
from pathlib import Path

from scripts.process_guest_iso_manifest import TARGETS, write_manifest


class ProcessGuestIsoManifestTest(unittest.TestCase):
    def test_exactly_fifteen_isos_and_checksums(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            self.assertEqual(["8.x", "9.x", "10.x"], TARGETS["almalinux"])
            self.assertEqual(["8.x", "9.x", "10.x"], TARGETS["oraclelinux"])
            self.assertEqual(["9", "10"], TARGETS["centosstream"])
            self.assertEqual(["44", "45"], TARGETS["fedora"])
            self.assertEqual(["14.5", "15.2"], TARGETS["freebsd"])
            self.assertEqual(["7.9", "8.0"], TARGETS["openbsd"])
            self.assertEqual(["10.2", "11.1"], TARGETS["netbsd"])
            self.assertEqual(["r151054r", "r151058", "r151060"], TARGETS["omnios"])
            self.assertEqual(["11.4.90", "10"], TARGETS["solaris"])
            self.assertEqual(["7"], TARGETS["unixware"])
            self.assertEqual(["6"], TARGETS["openserver"])
            self.assertEqual(["8.x", "9.x", "10.x"], TARGETS["rhel"])
            self.assertEqual(["15.7", "16.0", "16.1"], TARGETS["sles"])
            for family in TARGETS:
                (root / ("ABLESTACK-Tools-%s-test.iso" % family)).write_bytes(family.encode())
            manifest = write_manifest(root, "a" * 40, "123", "test")
            self.assertEqual(17, len(manifest["artifacts"]))
            self.assertEqual(["12", "13"], TARGETS["debian"])
            self.assertEqual(17, len((root / "SHA256SUMS").read_text().splitlines()))
            (root / "extra.iso").write_bytes(b"unexpected")
            with self.assertRaisesRegex(ValueError, "Unexpected ISO"):
                write_manifest(root, "a" * 40, "123", "test")

    def test_missing_iso_fails(self):
        with tempfile.TemporaryDirectory() as temporary:
            with self.assertRaisesRegex(ValueError, "Missing or unsafe ISO"):
                write_manifest(temporary, "a" * 40, "123", "test")


if __name__ == "__main__":
    unittest.main()
