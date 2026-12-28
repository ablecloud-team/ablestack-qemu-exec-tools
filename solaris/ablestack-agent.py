#!/usr/bin/python3
"""Solaris global zone COM2 guest service. The hypervisor owns the serial endpoint."""
import base64
import json
from itertools import count
import os
from pathlib import Path
import subprocess
import termios
import time
import tty
import uuid

CLOCK = '/usr/local/libexec/ablestack-clock'
COMMANDS = ('guest-ping', 'guest-info', 'guest-sync-delimited', 'guest-get-osinfo',
            'guest-get-time', 'guest-set-time', 'guest-exec', 'guest-exec-status')
COMMANDS += tuple('guest-file-' + op for op in ('open', 'close', 'read', 'write', 'seek', 'flush'))
jobs = {}


handles = {}
numbers = count(1)


def transfer(cmd, args):
    if cmd == 'guest-file-open':
        path = Path(args['path'])
        mode = args.get('mode', 'r').replace('b', '')
        if (path.parent != Path('/var/run/ablestack-transfer') or mode not in
                ('r', 'w', 'a', 'r+', 'w+', 'a+') or len(handles) >= 16):
            raise ValueError('invalid transfer')
        handle = next(numbers)
        handles[handle] = open(path, mode+'b', opener=lambda p, f: os.open(p, f | os.O_NOFOLLOW, 0o600))
        return handle
    handle = args['handle']
    stream = handles[handle]
    if cmd == 'guest-file-close':
        handles.pop(handle).close()
    elif cmd == 'guest-file-read':
        size = args.get('count', 4096)
        if not 0 < size <= 32768:
            raise ValueError('invalid count')
        data = stream.read(size)
        return {'count': len(data), 'buf-b64': base64.b64encode(data).decode(), 'eof': len(data) < size}
    elif cmd == 'guest-file-write':
        data = base64.b64decode(args['buf-b64'], validate=True)
        size = args.get('count', len(data))
        if not 0 <= size <= len(data) or stream.tell()+size > 4194304:
            raise ValueError('invalid count')
        return dict(count=stream.write(data[:size]), eof=False)
    elif cmd == 'guest-file-seek':
        origin = args['whence']
        origin = {'set': 0, 'cur': 1, 'end': 2}.get(origin, origin)
        if origin not in (0, 1, 2):
            raise ValueError('invalid origin')
        return dict(position=stream.seek(args['offset'], origin), eof=False)
    elif cmd == 'guest-file-flush':
        stream.flush()
    else:
        raise ValueError('unknown command')
    return {}


def invoke(cmd, args):
    if cmd.startswith('guest-file-'):
        return transfer(cmd, args)
    if cmd == 'guest-sync-delimited':
        return args['id']
    if cmd == 'guest-info':
        return dict(version='0.11.1', supported_commands=[
            dict(name=name, enabled=True, **{'success-response': True}) for name in COMMANDS])
    if cmd == 'guest-ping':
        return {}
    if cmd == 'guest-get-osinfo':
        return {'id': 'solaris', 'version-id': '10' if os.uname().release == '5.10' else '11.4.90', 'name': 'Oracle Solaris',
                'kernel-version': os.uname().version, 'kernel-release': os.uname().release,
                'machine': 'x86_64', 'pretty-name': 'Oracle Solaris 10' if os.uname().release == '5.10' else 'Oracle Solaris 11.4.90 CBE'}
    if cmd == 'guest-get-time':
        return time.time_ns()
    if cmd == 'guest-set-time':
        subprocess.run([CLOCK, str(int(args['time']))], check=True, timeout=3)
        return {}
    if cmd == 'guest-exec':
        path, argv = args['path'], args.get('arg', [])
        if not (path == CLOCK and len(argv) == 1 and argv[0].isdecimal()
                or path == '/usr/bin/python3' and argv[:-1] in (['-I', '-c'], ['-I', '-B', '-c'])):
            raise ValueError('unsupported program')
        with subprocess.Popen([path] + argv, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env={'PATH': '/usr/bin:/usr/sbin', 'HOME': '/'}) as process:
            try:
                out, err = process.communicate(timeout=25)
            except subprocess.TimeoutExpired:
                process.kill()
                process.communicate()
                raise
            status = dict(exited=True, exitcode=process.returncode)
            for name, data in [('out', out), ('err', err)]:
                if data:
                    status[name+'-data'] = base64.b64encode(data[:1048576]).decode()
                    if len(data) > 1048576:
                        status[name+'-truncated'] = True
            if len(jobs) >= 8:
                del jobs[next(iter(jobs))]
            jobs[process.pid] = status
            return dict(pid=process.pid)
    if cmd == 'guest-exec-status':
        return jobs.pop(args['pid'])
    raise ValueError('unsupported command')


def main():
    if os.uname().version != '11.4.90.212.0' and os.uname().release != '5.10':
        raise SystemExit('Unsupported Solaris release')
    Path('/var/run/ablestack-transfer').mkdir(mode=0o700, exist_ok=True)
    boot = Path('/var/run/ablestack-boot-id')
    if not boot.exists():
        boot.write_text(str(uuid.uuid4()))
    fd = os.open('/dev/term/b', os.O_RDWR | os.O_NOCTTY)
    tty.setraw(fd)
    cfg = termios.tcgetattr(fd)
    cfg[4] = cfg[5] = termios.B115200
    cfg[2] |= termios.CLOCAL | termios.CREAD
    termios.tcsetattr(fd, termios.TCSANOW, cfg)
    buf = bytearray()
    while True:
        chunk = os.read(fd, 4096)
        if not chunk:
            raise EOFError()
        for byte in chunk:
            if byte == 255:
                buf.clear()
            elif byte != 10:
                if len(buf) <= 65536:
                    buf.append(byte)
            else:
                prefix = b''
                try:
                    req = json.loads(buf)
                    cmd = req['execute']
                    if cmd == 'guest-sync-delimited':
                        prefix = b'\xff'
                    result = {'return': invoke(cmd, req.get('arguments', {}))}
                except Exception as exc:
                    result = {'error': {'class': 'GenericError', 'desc': type(exc).__name__}}
                buf.clear()
                block = memoryview(prefix + json.dumps(result).encode() + b'\n')
                while block:
                    block = block[os.write(fd, block):]


if __name__ == '__main__':
    main()
