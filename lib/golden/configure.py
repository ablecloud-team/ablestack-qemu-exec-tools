# Copyright 2026 ABLECLOUD. Apache-2.0.
"""Explicit image preparation only. Never reset live instance state."""
import os
from pathlib import Path
import shutil
import sys
import tempfile

PAYLOAD = Path(__file__).resolve().parent
HEADER = "# Managed by ABLESTACK golden image tools\n"
CFG = """datasource_list: [ ConfigDrive, NoCloud, CloudStack, None ]
preserve_hostname: false
disable_root: true
ssh_pwauth: false
ssh_deletekeys: true
allow_public_ssh_keys: true
growpart:
  mode: auto
  devices: ['/']
resize_rootfs: true
"""
DROPIN = """[Service]
ExecStartPre=-/usr/local/sbin/ablestack-cloudstack-lease
ExecStartPost=-/usr/bin/rm -f /run/systemd/netif/leases/ablestack-cloudstack
"""


# The SLES CloudStack datasource calls dhcpcd --dumplease if DOMAINNAME
# is absent. Its NetworkManager uses an internal client instead.
SLES_DOMAIN = r"""
domain=$(nmcli -t -f DHCP4.OPTION dev show "$iface" | awk -F ' = ' '/:domain_name = /{print $2;exit}')
if [[ ! $domain =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ || ${#domain} -gt 253 || $domain == *..* ]]; then
    domain=localdomain
fi
printf 'DOMAINNAME=%s\n' "$domain" >> "$path"
"""


def plan(family, version, python_dir):
    files = {}
    cfg = CFG
    fedora = family == "fedora" and version in ("44", "45")
    stream = family == "centos" and version in ("9", "10")
    # cloud-init 26.2 gates the stock CloudStack datasource on the DMI product.
    if (family, version) == ("ubuntu", "26.04") or stream or fedora:
        module = python_dir / "ablestack_cloud"
        files[module / "__init__.py"] = ("", 0o644)
        files[module / "DataSourceCloudStack.py"] = (
            (PAYLOAD / "DataSourceCloudStack.py").read_text(), 0o644)
        cfg += "datasource_pkg_list: [ ablestack_cloud ]\n"
    if (family, version) == ("debian", "13"):
        # The stock network-stage source reads systemd-networkd DHCP leases.
        cfg += "datasource:\n  CloudStack:\n    max_wait: 35\n    timeout: 5\n"
    elif (fedora or stream or
          (family == "rocky" and version.startswith("10.")) or
          (family == "sles" and version in ("15.7", "16.0", "16.1")) or
          (family in ("almalinux", "ol", "rhel") and version.startswith(("8.", "9.", "10.")))):
        # Fedora merges sbin into bin. Keep the no-symlink write policy.
        lease = Path("/usr/local/bin" if fedora else "/usr/local/sbin") / "ablestack-cloudstack-lease"
        helper = (PAYLOAD / "lease.sh").read_text()
        if family == "sles":
            helper += SLES_DOMAIN
        files[lease] = (helper, 0o755)
        unit = "cloud-init-network" if fedora else "cloud-init"
        files[Path(f"/etc/systemd/system/{unit}.service.d/20-ablestack.conf")] = (
            HEADER + DROPIN.replace("/usr/local/sbin/ablestack-cloudstack-lease", str(lease)), 0o644)
        cfg += "datasource:\n  CloudStack:\n    max_wait: 35\n    timeout: 5\n"
    elif (family, version) != ("ubuntu", "26.04"):
        raise SystemExit("Golden mode supports RHEL 8-10, SLES 15 SP7 and 16.0-16.1, Fedora 44-45, CentOS Stream 9-10, Oracle Linux 8-10, AlmaLinux 8-10, Rocky 10, Ubuntu 26.04 and Debian 13 only")
    files[Path("/etc/cloud/ds-identify.cfg")] = ("policy: enabled\n", 0o644)
    files[Path("/etc/cloud/cloud.cfg.d/99-ablestack-golden.cfg")] = (HEADER + cfg, 0o644)
    return files


def apply(files):
    # Reject conflicts before writing any file. Never follow a target symlink.
    for path, (content, _) in files.items():
        if path.is_symlink() or any(p.is_symlink() for p in path.parents):
            raise SystemExit("Symlink in golden configuration path: " + str(path))
        if path.exists() and path.read_text() != content:
            raise SystemExit("Conflicting configuration: " + str(path))
    for path, (content, mode) in files.items():
        if path.exists():
            continue
        path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=path.parent, delete=False, mode="w") as tmp:
            tmp.write(content)
        try:
            os.chmod(tmp.name, mode)
            os.link(tmp.name, path)
        finally:
            os.unlink(tmp.name)


def main():
    if os.geteuid() or len(sys.argv) != 3:
        raise SystemExit("Run the golden image installer as root")
    family, version = sys.argv[1:]
    required = ["cloud-init", "growpart", "wget"]
    if family == "fedora":
        required.extend(["nmcli", "curl", "btrfs"])
    elif family in ("rocky", "almalinux", "ol", "centos", "rhel"):
        required.extend(["nmcli", "curl", "xfs_growfs"])
    else:
        required.append("resize2fs")
    for tool in required:
        if not shutil.which(tool):
            raise SystemExit("Missing prerequisite: " + tool)
    py = Path("/usr/local/lib/python%d.%d/dist-packages" % sys.version_info[:2])
    if family in ("centos", "fedora"):
        import cloudinit
        py = Path(cloudinit.__file__).resolve().parent.parent
    if family in ("ubuntu", "centos", "fedora"):
        if str(py) not in sys.path:
            raise SystemExit("Missing local Python module path")
        from cloudinit.sources.DataSourceCloudStack import DataSourceCloudStack
        if not hasattr(DataSourceCloudStack, "ds_detect"):
            raise SystemExit("Unsupported cloud-init version")
    if (family, version) == ("debian", "13"):
        if not shutil.which("netplan") or not Path("/usr/lib/systemd/systemd-networkd").is_file():
            raise SystemExit("Debian 13 requires netplan and systemd-networkd")
        from cloudinit.sources import DataSourceCloudStack
        if not hasattr(DataSourceCloudStack, "DataSourceCloudStack"):
            raise SystemExit("Missing CloudStack datasource")
    files = plan(family, version, py)
    apply(files)
    print("Golden image configuration installed. Generalize offline before capture.")


if __name__ == "__main__":
    main()
