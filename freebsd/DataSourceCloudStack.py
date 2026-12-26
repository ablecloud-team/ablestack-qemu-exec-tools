# Copyright 2026 ABLECLOUD. Apache-2.0.
"""FreeBSD CloudStack network source for ABLESTACK guests."""
import ipaddress
import subprocess

from cloudinit import sources
from cloudinit.sources import DataSourceCloudStack as upstream


def sysctl(name):
    return subprocess.check_output(['/sbin/sysctl', '-n', name], text=True).strip()


def router(_distro):
    result = subprocess.run(['/sbin/route', '-n', 'get', 'default'],
                            capture_output=True, text=True, timeout=5)
    for line in result.stdout.splitlines():
        if line.strip().startswith('gateway:'):
            return str(ipaddress.IPv4Address(line.split()[1]))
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

    def _get_domainname(self):
        return None


def get_datasource_list(depends):
    return sources.list_from_depends(depends, [
        (DataSourceCloudStack, (sources.DEP_FILESYSTEM, sources.DEP_NETWORK)),
    ])
