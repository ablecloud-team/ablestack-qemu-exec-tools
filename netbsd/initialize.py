"""One-time Mold provisioning on a dedicated NetBSD image."""
import ipaddress
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import uuid
import yaml
from http.client import HTTPConnection


def run(*args):
    return subprocess.check_output(args, text=True, timeout=12).strip()


def seed():
    with tempfile.TemporaryDirectory() as root:
        for disk in Path('/dev').glob('cd[0-9]a'):
            try:
                subprocess.run(['/sbin/mount', '-t', 'cd9660', '-o', 'ro,nodev,nosuid,noexec', str(disk), root],
                               stderr=subprocess.DEVNULL, check=True, timeout=12)
            except subprocess.CalledProcessError:
                continue
            try:
                directory = Path(root)/'openstack/latest'
                file = directory/'meta_data.json'
                if not file.is_file():
                    continue
                data = json.loads(file.read_text())
                user = directory/'user_data'
                return data.get('hostname') or data['name'],list(data.get('public_keys',{}).values()),user.read_text() if user.is_file() else ''
            finally:
                run('/sbin/umount',root)
    for _ in range(30):
        try:
            lease = run('/sbin/dhcpcd','-U','vioif0')
        except subprocess.CalledProcessError:
            time.sleep(1)
            continue
        match = re.search(r"dhcp_server_identifier='?([0-9.]+)",lease,re.I)
        if match:
            address = str(ipaddress.IPv4Address(match[1]))
            def get(name, optional=False):
                conn = HTTPConnection(address,timeout=3)
                try:
                    conn.request('GET','/latest/'+name)
                    reply = conn.getresponse()
                    if optional and reply.status == 404:
                        return ''
                    if reply.status != 200:
                        raise ValueError('Metadata unavailable')
                    return reply.read(1048576).decode().strip()
                finally:
                    conn.close()
            return get('meta-data/local-hostname'),[get('meta-data/public-keys',True)],get('user-data',True)
        time.sleep(1)
    raise RuntimeError('No Mold seed')


def provision():
    name,keys,user = seed()
    if not re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9.-]{0,251}',name):
        raise ValueError('Invalid hostname')
    config = yaml.safe_load(user) if user.startswith('#cloud-config') else {}
    if not isinstance(config,dict):
        raise ValueError('Invalid cloud-config')
    for entry in config.get('chpasswd',{}).get('users',[]):
        password = entry['password']
        if entry['name']=='netbsd' and entry['type']=='hash' and re.fullmatch(r'\$2[ab]\$(?:0[4-9]|1[0-5])\$[./A-Za-z0-9]{53}',password):
            # NetBSD libcrypt rejects the 2b prefix. Both variants
            # use the same bcrypt calculation for passwords up to 72 bytes.
            run('/usr/sbin/usermod','-p','$2a$'+password[4:],'netbsd')
        else:
            raise ValueError('Expected netbsd bcrypt password')
    keys.extend(config.get('ssh_authorized_keys',[]))
    lines = [k.strip() for group in keys for k in group.splitlines() if k.strip()]
    if lines:
        if not all(re.fullmatch(r'(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp[0-9]+) [A-Za-z0-9+/=]+( .*|)',line) for line in lines):
            raise ValueError('Invalid public key')
        with tempfile.NamedTemporaryFile(mode='w') as tmp:
            tmp.write('\n'.join(lines)+'\n')
            tmp.flush()
            run('/usr/bin/install','-d','-o','netbsd','-m','700','/home/netbsd/.ssh')
            run('/usr/bin/install','-o','netbsd','-m','600',tmp.name,'/home/netbsd/.ssh/authorized_keys')
    if not lines and not config.get('chpasswd',{}).get('users'):
        raise ValueError('Missing login credential')
    run('/bin/hostname',name)
    with Path('/etc/rc.conf').open('a') as rc:
        rc.write('\nhostname="'+name+'"\n')
    marker.unlink()
    if user.startswith('#!'):
        subprocess.run(['/bin/sh'],input=user,text=True,check=True,timeout=120)
    for command in config.get('runcmd',[]):
        subprocess.run(command,shell=isinstance(command,str),check=True,timeout=120)


os.umask(0o077)
Path('/var/run/ablestack-boot-id').write_text(str(uuid.uuid4()))
marker = Path('/etc/ablestack-firstboot')
if marker.exists() and '--boot-only' not in sys.argv:
    provision()
