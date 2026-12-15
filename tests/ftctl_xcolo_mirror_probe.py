"""Run in a private network namespace with a KVM or TCG QEMU binary.

No guest image or external traffic. The second filter records the original
path, and a sink avoids depending on an OS driver to drain the virtual NIC.
"""
import argparse
import json
import os
import errno
from pathlib import Path
import select
import socket
import struct
import subprocess
import tempfile
import time


def probe(qemu, accel, guarded=True):
    with tempfile.TemporaryDirectory() as td, tempfile.TemporaryFile() as log:
        tx, back = socket.socketpair()
        capture = Path(td, "post-mirror")
        with socket.socket() as reserve:
            reserve.bind(("127.0.0.1", 0))
            endpoint = reserve.getsockname()
        net = "netdev=hostnet0,queue=tx,insert=behind,position=tail"
        args = [qemu, "-machine", "pc-i440fx-9.2,accel=" + accel, "-m", "64M",
                "-nodefaults", "-display", "none", "-S", "-qmp", "stdio",
                "-netdev", f"socket,id=hostnet0,fd={back.fileno()}",
                "-device", "virtio-net-pci,netdev=hostnet0,romfile=",
                "-chardev", f"socket,id=mirror0,host=127.0.0.1,port={endpoint[1]},server=on,wait=off"]
        if guarded:
            args += ["-object", f"filter-buffer,id=ftctl-ingress,{net},interval=600000000"]
        args += ["-object", f"filter-mirror,id=m0,{net},outdev=mirror0,vnet_hdr_support=on",
                 "-chardev", f"file,id=sink,path={capture}",
                 "-object", f"filter-redirector,id=observe,{net},outdev=sink"]
        proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=log, pass_fds=[back.fileno()])
        back.close()

        def recv():
            while True:
                if not select.select([proc.stdout], [], [], 5)[0]:
                    raise TimeoutError("QMP timeout")
                line = proc.stdout.readline()
                if not line:
                    raise RuntimeError(os.pread(log.fileno(), 2000, 0))
                obj = json.loads(line)
                if "event" not in obj:
                    return obj

        def qmp(command, **kw):
            proc.stdin.write((json.dumps(dict(execute=command, arguments=kw)) + "\n").encode())
            proc.stdin.flush()
            reply = recv()
            if "error" in reply:
                raise RuntimeError(reply)
            return reply["return"]

        def send(seq):
            frame = bytes.fromhex("ffffffffffff02000000000188b5") + f"probe-{seq:03d}".encode().ljust(46, b"x")
            tx.sendall(struct.pack("!I", len(frame)) + frame)
            return frame

        def mirror_read(peer, expected):
            buf = b""
            while len(buf) < len(expected) * 68:
                part = peer.recv(4096)
                if not part:
                    raise RuntimeError("unexpected EOF")
                buf += part
            assert buf == b"".join(struct.pack("!II", len(pkt), 0) + pkt for pkt in expected)
            assert not select.select([peer], [], [], .1)[0], "unexpected duplicates"

        def errors():
            return [line for line in os.pread(log.fileno(), 65536, 0).decode().splitlines()
                    if "filter mirror send failed" in line]

        try:
            if "QMP" not in recv() or qmp("qmp_capabilities") != {}:
                raise RuntimeError("QMP greeting")
            assert qmp("query-status")["running"] is False
            early = [send(1), send(2)]
            time.sleep(.25)
            if guarded:
                assert not errors() and not capture.stat().st_size
            with socket.create_connection(endpoint, timeout=2) as peer:
                time.sleep(.1)
                if guarded:
                    qmp("qom-set", path="/objects/ftctl-ingress", property="status", value="off")
                    qmp("object-del", id="ftctl-ingress")
                    mirror_read(peer, early)
                    assert not errors()
                else:
                    assert len(errors()) == len(early), errors()
                qmp("cont")
                after = [send(i) for i in range(3, 10)]
                mirror_read(peer, after)
            initial = errors()
            count = len(initial)
            if count and "errno=" in initial[0]:
                assert all(f"errno={errno.ENOTCONN}" in msg for msg in initial), initial
            time.sleep(.2)
            disconnected = send(10)
            time.sleep(.2)
            assert len(errors()) == count + 1, errors()
            loss = errors()[-1]
            if "errno=" in loss:
                assert any(loss.endswith(f"errno={value}") for value in
                           (errno.EPIPE, errno.ECONNRESET, errno.ENOTCONN)), loss
            with socket.create_connection(endpoint, timeout=2) as peer:
                time.sleep(.1)
                final = send(11)
                mirror_read(peer, [final])
            qmp("quit")
            assert proc.wait(timeout=4) == 0
            original = capture.read_bytes()
            expected = early + after + [disconnected, final]
            assert original == b"".join(struct.pack("!I", len(pkt)) + pkt for pkt in expected)
            print(json.dumps(dict(accel=accel, guarded=guarded, original=len(expected),
                                  before_connection=count, connected=len(after), reconnected=1,
                                  initial=initial, diagnostic=loss)))
        finally:
            tx.close()
            if proc.poll() is None:
                proc.kill()
                proc.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("qemu")
    parser.add_argument("--accel", default="kvm", choices=("kvm", "tcg"))
    args = parser.parse_args()
    if {name for _, name in socket.if_nameindex()} != {"lo"}:
        parser.error("run in an isolated network namespace")
    for gated in (False, True):
        probe(args.qemu, args.accel, gated)
