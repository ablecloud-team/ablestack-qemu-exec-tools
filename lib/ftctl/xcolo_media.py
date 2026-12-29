#!/usr/bin/env python3
# Copyright 2026 ABLECLOUD. Licensed under the Apache License, Version 2.0.
"""Validate FT file-backed CD media without changing the domain or its devices."""
import fcntl
import re
import subprocess
import hashlib
import json
import os
import stat
import sys
from xml.etree import ElementTree as ET


def media(xml):
    result = []
    root = xml if isinstance(xml, ET.Element) else ET.parse(xml).getroot()
    for disk in root.findall("./devices/disk[@device='cdrom']"):
        source = disk.find("source")
        if source is None or not source.attrib:
            continue
        path = source.get("file")
        if path:
            if not os.path.isabs(path) or any(ord(c) < 32 for c in path):
                raise ValueError("invalid_cdrom_path")
            result.append(path)
    return result


# A KVM agent can retire a transient netfs pool when another VM stops.
# Only re-open an existing, proven Mold export. Never copy the userdata ISO.
def source_for(vm, path):
    if not re.fullmatch(r'i-[0-9]+-[0-9]+-VM', vm) or os.path.basename(path) != vm + '.iso':
        return None
    target = os.path.dirname(path)
    if not re.fullmatch(r'/mnt/[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}', target):
        return None
    return target


def mounted(target):
    result = subprocess.run(['findmnt', '-rn', '-M', target, '-o', 'SOURCE,FSTYPE'],
                            capture_output=True, text=True, timeout=3)
    if result.returncode == 1 and not result.stdout and not result.stderr:
        return None
    fields = result.stdout.split()
    if result.returncode or len(fields) != 2 or fields[1] not in ('nfs', 'nfs4'):
        raise ValueError('unexpected_media_mount')
    return fields[0]


def parsed_source(source):
    host, sep, export = source.partition(':')
    if not sep or not re.fullmatch(r'[a-zA-Z0-9.-]+', host) or not re.fullmatch(
            r'(?:/[a-zA-Z0-9_-]+)*/configdrive', export):
        raise ValueError('invalid_configdrive_export')
    return host, export


def verify_pool(target, source):
    name = os.path.basename(target)
    xml = subprocess.check_output(['virsh', '-c', 'qemu:///system', 'pool-dumpxml', name],
                                  timeout=4, stderr=subprocess.DEVNULL)
    root = ET.fromstring(xml)
    host, export = parsed_source(source)
    if (root.get('type') != 'netfs' or root.findtext('uuid') != name or root.findtext('name') != name
            or root.findtext('target/path') != target or root.find('source/host').get('name') != host
            or root.find('source/dir').get('path') != export):
        raise ValueError('configdrive_pool_identity_mismatch')


def recover_pool(vm, path, source):
    target = source_for(vm, path)
    if not target or not source or os.path.realpath(target) != target:
        raise ValueError('unverified_configdrive_path')
    host, export = parsed_source(source)
    if mounted(target) == source:
        return
    # Only the locally configured management server is a permitted *new* NFS origin.
    with open('/etc/cloudstack/agent/agent.properties', encoding='utf-8') as cfg:
        allowed = {part.strip().split('@')[0] for line in cfg if line.startswith('host=')
                   for part in line.strip()[5:].split(',')}
    if host not in allowed:
        raise ValueError('unapproved_configdrive_server')
    name = os.path.basename(target)
    with open('/run/ablestack-vm-ftctl/configdrive-' + name + '.lock', 'a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        actual = mounted(target)
        if actual is None:
            if os.path.lexists(target) and (not os.path.isdir(target) or os.listdir(target)):
                raise ValueError('configdrive_target_occupied')
            # Build fresh XML, not remote options or arbitrary mount commands.
            pool = ET.Element('pool', type='netfs')
            ET.SubElement(pool, 'name').text = name
            ET.SubElement(pool, 'uuid').text = name
            spec = ET.SubElement(pool, 'source')
            ET.SubElement(spec, 'host', name=host)
            ET.SubElement(spec, 'dir', path=export)
            ET.SubElement(spec, 'format', type='auto')
            ET.SubElement(ET.SubElement(pool, 'target'), 'path').text = target
            subprocess.run(['virsh', '-c', 'qemu:///system', 'pool-create', '/dev/stdin'],
                           input=ET.tostring(pool), capture_output=True, timeout=8, check=True)
            print('configdrive_pool_reopened')
        if mounted(target) != source:
            raise ValueError('configdrive_mount_mismatch')
        verify_pool(target, source)


def inspect(vm, paths):
    records = []
    for path in paths:
        managed = os.path.basename(path) == vm + ".iso" and vm.startswith("i-")
        try:
            if not stat.S_ISREG(os.stat(path).st_mode):
                raise ValueError("not_regular")
            with open(path, "rb") as stream:
                size = os.fstat(stream.fileno()).st_size
                if not size or not stream.read(1):
                    raise ValueError("empty")
                digest = None
                if managed:
                    if size > 64 * 1024 * 1024:
                        raise ValueError("oversize")
                    stream.seek(0)
                    digest = hashlib.sha256(stream.read(size)).hexdigest()
        except (OSError, ValueError) as exc:
            # Paths identify the offending device. Never log ISO contents.
            raise ValueError("%s:%s:%s" % ("configdrive_candidate" if managed else "cdrom",
                                           getattr(exc, "errno", None) or str(exc), path)) from exc
        target = source_for(vm, path)
        source = mounted(target) if target else None
        if source:
            verify_pool(target, source)
        records.append([path, size, digest, source])
    return records


def attest(vm, request):
    name, uuid, paths = json.loads(request)
    if not re.fullmatch(r'i-[0-9]+-[0-9]+-VM', name) or not uuid:
        raise ValueError('invalid_peer_identity')
    live = ET.fromstring(subprocess.check_output(
        ['virsh', '-c', 'qemu:///system', 'dumpxml', name], timeout=4))
    if live.findtext('uuid') != uuid or not live.get('id') or paths != media(live):
        raise ValueError('standby_media_identity_changed')
    return inspect(vm, paths)


def verify(vm, expected):
    for path, _, _, source in expected:
        if source:
            recover_pool(vm, path, source)
    if inspect(vm, [item[0] for item in expected]) != expected:
        raise ValueError('peer_media_mismatch')


if __name__ == "__main__":
    try:
        op, vm, arg = sys.argv[1:4]
        if op == "local":
            print(json.dumps(inspect(vm, media(arg)), separators=(",", ":")))
        elif op == "request":
            paths = media(arg)
            if paths:
                print(json.dumps([sys.argv[4], ET.parse(arg).findtext("uuid"), paths], separators=(",", ":")))
        elif op == "attest":
            print(json.dumps(attest(vm, arg), separators=(",", ":")))
        elif op in ("peer", "restore"):
            expected = json.loads(arg)
            if op == "restore" and [r[0] for r in expected] != media(sys.argv[4]):
                raise ValueError("unexpected_cutback_media")
            verify(vm, expected)
        else:
            raise ValueError("unknown_media_operation")
    except (OSError, ValueError, ET.ParseError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
