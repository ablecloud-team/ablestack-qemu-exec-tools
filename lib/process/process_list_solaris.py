#!/usr/bin/python3
# Copyright 2026 ABLECLOUD. Apache-2.0.
"""Solaris snapshots never include arguments, environment or open files."""
import base64
import datetime
import json
import os
from pathlib import Path
import signal
import socket
import sys
import time
import uuid

import pwd
import struct


def psinfo(pid):
    # Solaris amd64 psinfo_t through pr_fname. Never read pr_psargs.
    with open('/proc/%d/psinfo' % pid, 'rb', buffering=0) as f:
        data = f.read(152)
    if len(data) != 152 or struct.unpack_from('<i', data, 8)[0] != pid:
        raise ProcessLookupError(pid)
    seconds, ns = struct.unpack_from('<qq', data, 88)
    return dict(pid=pid, ppid=struct.unpack_from('<i', data, 12)[0],
                euid=struct.unpack_from('<I', data, 28)[0],
                rss=struct.unpack_from('<Q', data, 56)[0] * 1024,
                ticks=str(seconds * 1000000 + ns // 1000),
                name=data[136:152].split(b'\0')[0].decode(errors='replace'),
                state='running' if struct.unpack_from('<i', data, 4)[0] else 'zombie')


def boot_id():
    return 'solaris:' + str(uuid.UUID(Path('/var/run/ablestack-boot-id').read_text().strip()))


def collect(request):
    boot = boot_id()
    vm = request['authority']['vmUuid']
    end = time.monotonic() + min(3, request['budgetMs'] / 1000)
    now = datetime.datetime.now(datetime.timezone.utc)
    result = dict(schemaVersion='1.0', kind='snapshot', requestId=request['requestId'],
                  authority=request['authority'], snapshotId=str(uuid.uuid4()), bootId=boot,
                  observedAt=now.isoformat(timespec='milliseconds').replace('+00:00', 'Z'),
                  expiresAt=(now + datetime.timedelta(seconds=10)).isoformat(timespec='milliseconds').replace('+00:00', 'Z'),
                  status='OK', truncated=False, totalKnown=None, processes=[])
    managed = None
    try:
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(1)
            client.connect('/var/run/ablestack-worker/control')
            client.sendall(b'{"query":true}\n')
            managed = json.loads(client.makefile('rb').read(2048))
    except (OSError, ValueError):
        pass
    size = 4096
    for pid in sorted(int(n) for n in os.listdir('/proc') if n.isdecimal()):
        if pid < 1:
            continue
        try:
            proc = psinfo(pid)
            try:
                owner = pwd.getpwuid(proc['euid']).pw_name
            except KeyError:
                owner = str(proc['euid'])
            row = dict(identity=dict(vmUuid=vm, bootId=boot, pid=pid, startTicks=proc['ticks']),
                       name=proc['name'], ppid=proc['ppid'], owner=owner,
                       state=proc['state'], memoryBytes=proc['rss'],
                       cpuPercent=None, services=[], allowedActions=[])
            if not row['name']:
                continue
        except (FileNotFoundError, ProcessLookupError):
            continue
        except OSError:
            result['status'] = 'PARTIAL'
            continue
        # The root supervisor owns one unreaped child. Use its original
        # identity only while both the child and parent PID still match.
        if (managed and managed['identity']['pid'] == pid
                and managed['identity']['bootId'] == boot
                and managed.get('supervisor') == row['ppid']):
            row['identity']['startTicks'] = managed['identity']['startTicks']
            row['services'] = [managed['service']]
        size += len(json.dumps(row)) + 1
        if size >= 1048576 or len(result['processes']) >= 10000 or time.monotonic() > end:
            result.update(status='PARTIAL', truncated=True)
            break
        result['processes'].append(row)
    if boot_id() != boot:
        raise ValueError('Boot changed')
    if result["status"] == "OK":
        result["totalKnown"] = len(result["processes"])
    return result


if __name__ == '__main__':
    if len(sys.argv) != 3 or sys.argv[1] != '--request-base64':
        sys.exit(2)
    data = json.loads(base64.b64decode(sys.argv[2], validate=True))
    if data.get('operation') != 'process.list' or data.get('schemaVersion') != '1.0':
        sys.exit(2)
    signal.alarm(4)
    print(json.dumps(collect(data), separators=(',', ':')))
