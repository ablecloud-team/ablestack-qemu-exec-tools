#!/usr/local/bin/python3
# Copyright 2026 ABLECLOUD. Apache-2.0.
"""OpenBSD snapshots never include arguments, environment or open files."""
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

import psutil


def boot_id():
    return 'openbsd:' + str(uuid.UUID(Path('/var/run/ablestack-boot-id').read_text().strip()))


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
    for pid in psutil.pids():
        if pid < 1:
            continue
        try:
            proc = psutil.Process(pid)
            start = str(round(proc.create_time() * 1000000))
            with proc.oneshot():
                row = dict(identity=dict(vmUuid=vm, bootId=boot, pid=pid, startTicks=start),
                           name=proc.name()[:256], ppid=proc.ppid(), owner=proc.username()[:256],
                           state=proc.status(), memoryBytes=proc.memory_info().rss,
                           cpuPercent=None, services=[], allowedActions=[])
            if not proc.is_running() or not row['name']:
                continue
        except (psutil.NoSuchProcess, psutil.ZombieProcess):
            continue
        except (psutil.AccessDenied, OSError, KeyError):
            result['status'] = 'PARTIAL'
            continue
        # OpenBSD shifts process wall-clock start times on settimeofday.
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
