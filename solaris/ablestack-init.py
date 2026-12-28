#!/usr/bin/python3
"""Run only on an explicitly prepared image, on a trusted Mold provisioning network."""
import glob
import http.client
import ipaddress
import json
import os
from pathlib import Path
import re
import subprocess as sp
import time

ARM = Path('/var/db/ablestack-firstboot')
MOUNT = Path('/var/run/ablestack-config')


def command(*args):
    return sp.check_output(args, text=True, timeout=15, stderr=sp.DEVNULL).strip()


def grow():
    if os.uname().release == '5.10':
        command('/usr/bin/python3', '-I', '-B', '/usr/local/libexec/ablestack/ablestack-grow10.py')
        return
    pool = command('/usr/sbin/zpool', 'status', 'rpool')
    leaves = re.findall(r'^\s+(c\d+t\d+d\d+)\s+ONLINE\b', pool, re.M)
    if len(leaves) == 1 and re.search(r'^\s+rpool\s+ONLINE\b', pool, re.M):
        command('/usr/sbin/zpool', 'online', '-e', 'rpool', leaves[0])


def read_file(path):
    with path.open('rb') as stream:
        data = stream.read(1048577)
    if len(data) > 1048576:
        raise ValueError('oversized metadata')
    return data


def solaris10_media(inventory):
    # A stale ATA node may stall the entire guest during a mount probe.
    # Use only live QEMU optical drives and probe p0 once per drive.
    # Size can be reported as zero after unmount even with media present.
    for block in re.split(r'(?m)^(?=c[0-9]+t[0-9]+d[0-9]+\s+Soft Errors:)', inventory):
        dev = re.match(r'(c[0-9]+t[0-9]+d[0-9]+)\s+Soft Errors:', block)
        if dev and re.search(r'Product:\s+QEMU DVD-ROM\s', block):
            yield '/dev/dsk/' + dev[1] + 'p0'


def config_devices():
    if os.uname().release == '5.10':
        return solaris10_media(command('/usr/bin/iostat', '-En'))
    return sorted(glob.glob('/dev/dsk/*p0') + glob.glob('/dev/dsk/*s2'))


def config_drive():
    MOUNT.mkdir(exist_ok=True, mode=0o700)
    for dev in config_devices():
        try:
            command('/usr/sbin/mount', '-F', 'hsfs', '-o', 'ro,nosuid', dev, str(MOUNT))
        except sp.CalledProcessError:
            continue
        try:
            root = MOUNT / 'openstack/latest'
            if (root / 'meta_data.json').is_file():
                meta = json.loads(read_file(root / 'meta_data.json'))
                data = root / 'user_data'
                return meta, read_file(data) if data.is_file() else b''
        finally:
            command('/usr/sbin/umount', str(MOUNT))


def dhcp_seed():
    server = str(ipaddress.IPv4Address(command('/sbin/dhcpinfo', 'ServerID')))

    def fetch(key, optional=False):
        conn = http.client.HTTPConnection(server, timeout=3)
        try:
            conn.request('GET', '/latest/'+key)
            response = conn.getresponse()
            if optional and response.status == 404:
                return b''
            if response.status != 200:
                raise ValueError(key)
            value = response.read(1048577)
            if len(value) > 1048576:
                raise ValueError(key)
            return value
        finally:
            conn.close()

    return dict(hostname=fetch('meta-data/local-hostname').decode().strip(),
                public_keys=fetch('meta-data/public-keys', True).decode().splitlines()), fetch('user-data', True)


def apply(meta, data):
    name = meta.get('hostname') or meta.get('name')
    if not name or not re.fullmatch('[A-Za-z0-9][A-Za-z0-9.-]{0,62}', name):
        raise ValueError('invalid hostname')
    if data and not data.startswith((b'#!/bin/sh\n', b'#!/usr/bin/bash\n')):
        raise ValueError('requires shell user-data')
    keys = meta.get('public_keys', {})
    if isinstance(keys, dict):
        keys = keys.values()
    valid = [k.strip() for k in keys if re.fullmatch(
        r'(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256) [A-Za-z0-9+/=]+( [^\r\n]*)?', k.strip())]
    if not valid and not data:
        raise ValueError('missing provisioning input')
    command('/usr/bin/hostname', name)
    if os.uname().release == '5.10':
        Path('/etc/nodename').write_text(name+'\n')
    if valid:
        import pwd
        user = pwd.getpwnam('solaris')
        home = Path(user.pw_dir)
        if not home.is_dir() or home.stat().st_uid != user.pw_uid:
            raise ValueError('solaris home not mounted')
        ssh = home / '.ssh'
        ssh.mkdir(mode=0o700, exist_ok=True)
        if ssh.is_symlink():
            raise ValueError('unsafe ssh directory')
        auth = ssh / 'authorized_keys'
        content = '\n'.join(valid)+'\n'
        if auth.is_symlink():
            raise ValueError('unsafe key file')
        if auth.exists():
            if auth.read_text() != content:
                raise ValueError('existing SSH keys')
        else:
            with auth.open('x') as stream:
                stream.write(content)
        os.chown(auth, user.pw_uid, user.pw_gid)
        os.chown(ssh, user.pw_uid, user.pw_gid)
    ARM.rename(ARM.with_suffix('.started'))
    if data:
        sp.run([data.splitlines()[0][2:].decode()], input=data, check=True, timeout=150)
    ARM.with_suffix('.started').rename(ARM.with_suffix('.done'))


if __name__ == '__main__':
    os.umask(0o077)
    grow()
    if ARM.is_file():
        # A captured DHCP lease must not leak into a clone on a different VLAN.
        # A freshly sealed image has a persistent net0 but no DHCP object yet.
        if os.uname().release != '5.10' and 'net0/v4' not in command('/usr/sbin/ipadm', 'show-addr', '-p', '-o', 'addrobj').splitlines():
            sp.run(['/usr/sbin/ipadm', 'create-addr', '-T', 'dhcp', '-w', '0', 'net0/v4'],
                   timeout=15, check=False)
        for attempt in range(40):
            try:
                seed = config_drive() or dhcp_seed()
                break
            except (OSError, ValueError, sp.SubprocessError, http.client.HTTPException):
                time.sleep(3)
        else:
            raise SystemExit('no provisioning data')
        apply(*seed)
