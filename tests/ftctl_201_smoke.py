"""Run with python3 tests/ftctl_201_smoke.py on a Linux QEMU test runner."""
import os
import sys
import tempfile
import time
import subprocess as sp
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'lib' / 'ftctl'))
import xcolo_verify as verify

M = verify.MIB
for size in (1024, 32*M, 32*M+512, 33*M, 100<<30, 1<<40):
    windows = list(verify.ranges(size, 'gen'))
    assert windows == list(verify.ranges(size, 'gen'))
    assert sum(n for _, n in windows) <= 32*M and sum(n for _, n in windows) < size
    assert all(i % 512 == n % 512 == 0 and i+n <= size for i,n in windows)
    assert all(i+n <= j for (i,n),(j,_) in zip(windows,windows[1:]))

# Standalone, read-only test NBD server restricted to loopback.
import socket
with socket.socket() as sock:
    sock.bind(('127.0.0.1', 0))
    port = sock.getsockname()[1]
with tempfile.TemporaryDirectory() as d:
    source = d+'/source'
    target = d+'/target'
    size = 1<<40
    with open(source,'wb') as f:
        f.truncate(size)
        f.seek(1052672)
        f.write(b'X')
    sp.run(['qemu-img','convert','-f','raw','-O','qcow2','-o','extended_l2=on',source,target],check=True)
    assert verify.compare(source, target, 'qcow2', None, 'local', 'raw', True) == 0
    name = 'ftctl-xcolo-seed-test-sdb'
    uri = f'nbd://127.0.0.1:{port}/{name}'
    proc = sp.Popen(['qemu-nbd','--read-only','--persistent','--shared=8','--bind','127.0.0.1',
                     '--port',str(port),'--export-name',name,'-f','raw',source])
    try:
        for _ in range(50):
            if sp.run(['qemu-img','info',uri],capture_output=True).returncode == 0:
                break
            time.sleep(.05)
        def check(size=size):
            return verify.compare(uri,target,'qcow2',size,'gen')
        assert check() == 0
        assert check(size-512)==2
        for pos in (1052672, windows[10][0],size-512,3*M):
            for val in (1,0):
                pattern = (88 if pos == 1052672 else 0) ^ val
                sp.run(['qemu-io','-f','qcow2','-c',f'write -P {pattern} {pos} 512',target],
                       check=True,capture_output=True)
                if val:
                    assert check() == int(pos != 3*M)
            if pos == 1052672:
                sp.run(['qemu-io','-f','qcow2','-c',f'write -P 0 {pos+1} 511',target],
                       check=True,capture_output=True)
        with patch.object(verify.subprocess,'run',side_effect=sp.TimeoutExpired('qemu-img',60)):
            try:
                check()
            except sp.TimeoutExpired:
                pass
            else:
                raise AssertionError('timeout accepted')
    finally:
        proc.terminate()
        proc.wait(timeout=10)
print('bounded comparison OK')

# Check that retention preserves the original inode and creates an
# independent recovery image even after the destination has been written.
import xcolo_retention as retention
with tempfile.TemporaryDirectory() as d:
    image = Path(d) / "old"
    backup = Path(d) / "saved"
    sp.run(["qemu-img", "create", "-q", "-f", "qcow2", str(image), "1T"], check=True)
    sp.run(["qemu-io", "-f", "qcow2", "-c", "write -P 35 512 512", str(image)], check=True)
    disk = dict(source=str(image), path=str(backup), size=1<<40,
                source_fingerprint=retention.fingerprint(image))
    retention.save_live_member(disk)
    assert retention.fingerprint(image) == disk["source_fingerprint"]
    assert retention.identity_matches(backup, disk["identity"])
    assert backup.stat().st_blocks * 512 < 32 * M
    sp.run(["qemu-io", "-f", "qcow2", "-c", "write -P 22 512 512", str(image)], check=True)
    sp.run(["qemu-io", "-r", "-f", "qcow2", "-c", "read -P 35 512 512", str(backup)], check=True)
    print("independent retention OK")
