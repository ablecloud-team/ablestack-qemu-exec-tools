#!/usr/bin/python3
# SPDX-License-Identifier: Apache-2.0
"""Incremental, per-attempt mirror diagnostics. Never controls VM ownership."""
import argparse
import collections
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def classify(line):
    if b"filter mirror send failed" not in line.lower():
        return None
    number = re.search(rb"\berrno=([0-9]{1,4})\b", line)
    if number:
        return "errno_" + number[1].decode()
    if b"Operation not permitted" in line:
        return "legacy_eperm_ambiguous"
    if b"Input/output error" in line:
        return "legacy_eio"
    return "unspecified"


def anchor(stream, offset):
    stream.seek(max(0, offset - 96))
    return hashlib.sha256(stream.read(min(offset, 96))).hexdigest()


def scan(cursor, log, generation, phase):
    """Only commit complete lines. A rotated/truncated log is a new byte stream."""
    with Path(str(cursor) + '.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if phase == 'begin':
            saved = dict(generation=generation, armed=False, failure='', total=0)
        else:
            saved = json.loads(cursor.read_text())
            if generation != saved['generation']:
                raise ValueError("generation_changed")
        counts = collections.Counter()
        try:
            stream = log.open('rb')
        except FileNotFoundError:
            if phase != 'begin':
                raise
            saved.update(file=None, offset=0, anchor='')
        else:
            with stream:
                stat = os.fstat(stream.fileno())
                file_id = [stat.st_dev, stat.st_ino]
                if phase == 'begin':
                    offset = stat.st_size
                else:
                    offset = saved['offset']
                    if type(offset) is not int or offset < 0:
                        raise ValueError("invalid_offset")
                    if (saved['file'] != file_id or stat.st_size < offset
                            or anchor(stream, offset) != saved['anchor']):
                        offset = 0
                    stream.seek(offset)
                    while stream.tell() < stat.st_size:
                        line = stream.readline(stat.st_size - stream.tell())
                        if not line.endswith(b'\n'):
                            break
                        reason = classify(line)
                        if reason:
                            counts[reason] += 1
                            if saved['armed'] and not saved['failure']:
                                saved['failure'] = reason
                        offset = stream.tell()
                saved.update(file=file_id, offset=offset, anchor=anchor(stream, offset))
        saved['total'] += sum(counts.values())
        window = 'protected' if saved['armed'] else 'startup'
        if phase == 'arm':
            saved['armed'] = True
        elif phase in ('transfer', 'active') and not saved['armed']:
            raise ValueError('channel_not_armed')
        result = dict(counts=counts, window=window, total=saved['total'],
                      failure=saved['failure'], offset=saved['offset'])
        if phase == 'active':
            # The runtime monitor owns recovery once the pair has been validated.
            saved['failure'] = ''
        with tempfile.NamedTemporaryFile('w', dir=cursor.parent, delete=False) as out:
            json.dump(saved, out)
        try:
            os.replace(out.name, cursor)
        finally:
            Path(out.name).unlink(missing_ok=True)
        return result


def socket_counters(mirror, compare):
    output = subprocess.run(['ss', '-Hntio', 'state', 'established'], timeout=4,
                            capture_output=True, text=True, check=True).stdout
    ports = {}
    current = None
    for line in output.splitlines():
        parts = line.split()
        if len(parts) >= 4 and parts[0].isdigit() and parts[1].isdigit():
            current = parts[2].rsplit(':', 1)[-1]
            ports[current] = 0
        if current is not None:
            match = re.search(r'\bbytes_acked:(\d+)', line)
            if match:
                ports[current] = int(match[1])
    if str(mirror) not in ports or str(compare) not in ports:
        return -1
    return ports[str(mirror)]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('cursor', type=Path)
    parser.add_argument('log', type=Path)
    parser.add_argument('generation')
    parser.add_argument('phase', choices=['begin', 'arm', 'check', 'transfer', 'active', 'inspect'])
    parser.add_argument('ports', nargs='*')
    args = parser.parse_args()
    if args.phase == 'inspect':
        state = json.loads(args.cursor.read_text())
        if state['generation'] != args.generation:
            raise ValueError('generation_changed')
        print(state['failure'] or 'none')
        return
    count = socket_counters(*args.ports) if args.phase == 'active' else 0
    result = scan(args.cursor, args.log, args.generation, args.phase)
    print(result['window'], result['offset'], result['total'], result['failure'] or 'none', count)
    for reason, occurrences in result['counts'].items():
        print(reason, occurrences)


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        print(type(exc).__name__, file=sys.stderr)
        sys.exit(2)
