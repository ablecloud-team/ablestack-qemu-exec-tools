# Copyright 2026 ABLECLOUD. Apache-2.0.
"""FreeBSD CloudStack network source for ABLESTACK guests."""
import ipaddress
import re
import subprocess
from pathlib import Path

from cloudinit import sources
from cloudinit.sources import DataSourceCloudStack as upstream


def sysctl(name):
    return subprocess.check_output(['/sbin/sysctl', '-n', name], text=True).strip()


def router(_distro):
    result = subprocess.run(['/sbin/route', '-n', 'get', 'default'],
                            capture_output=True, text=True, timeout=5)
    interface = re.search(r"interface: (\w+)", result.stdout)
    if not interface:
        return None
    # In a shared network the VR provides DHCP but is not the default gateway.
    nic = interface.group(1)
    try:
        leases = Path('/var/db/dhclient.leases.' + nic).read_text()
        addresses = subprocess.check_output(['/sbin/ifconfig', nic, 'inet'],
                                            text=True, timeout=5)
        for lease in reversed(leases.split('lease {')):
            address = re.search(r'fixed-address ([0-9.]+);', lease)
            server = re.search(r'option dhcp-server-identifier ([0-9.]+);', lease)
            if address and server and 'inet ' + address[1] + ' ' in addresses:
                return str(ipaddress.IPv4Address(server[1]))
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return None


class DataSourceCloudStack(upstream.DataSourceCloudStack):
    @staticmethod
    def ds_detect():
        return sysctl('hw.model') != '' and subprocess.run(
            ['/bin/kenv', '-q', 'smbios.system.product'], capture_output=True,
            text=True).stdout.strip() in ('ABLESTACK CELL Hypervisor', 'CloudStack')

    def _get_data(self):
        saved = upstream.get_vr_address
        try:
            upstream.get_vr_address = router
            return super()._get_data()
        finally:
            upstream.get_vr_address = saved

    def _crawl_metadata(self):
        # Password management is disabled for key-only FreeBSD templates.
        from cloudinit.sources.helpers import ec2
        self.userdata_raw = ec2.get_instance_userdata(self.api_ver, self.metadata_address)
        self.metadata = ec2.get_instance_metadata(self.api_ver, self.metadata_address)
        return True

    def _get_domainname(self):
        return None


def get_datasource_list(depends):
    return sources.list_from_depends(depends, [
        (DataSourceCloudStack, (sources.DEP_FILESYSTEM, sources.DEP_NETWORK)),
    ])
