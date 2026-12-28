# ABLESTACK Tools for Oracle Solaris

This single OS-family ISO targets Solaris 10 1/13 and 11.4.90.212.0 CBE amd64 global zones.
It contains no Oracle binaries. For 11.4 use Q35, Mold SMBIOS, Modern VirtIO networking
and a dedicated COM2 connected only to the trusted hypervisor. Treat access
to that socket as guest root access. Do not expose it over the network.
After verifying the release digest mount the ISO read-only
with Rock Ridge and run /usr/bin/bash ./install-solaris.sh as root.
Check svcs -p application/ablestack-agent. The native SMF service implements
the Mold subset of the QGA protocol, not the upstream qemu-ga binary.
File operations are confined to /var/run/ablestack-transfer.
Host clock correction also requires Mold KVM support.
The worker remains disabled unless a root-owned /usr/local/etc/ablestack-worker.json
is provisioned and application/ablestack-worker is enabled.

Image preparation: provision the solaris account with an empty .ssh directory.
Only on a private image intended for a trusted metadata network create
/var/db/ablestack-firstboot immediately before powering off. The next boot
consumes OpenStack ConfigDrive or Mold DHCP metadata and applies the SSH keys.
Only shell user-data with #!/bin/sh or #!/usr/bin/bash is supported. It runs
as root once. Do not enable provisioning on an untrusted network.
The init service also expands a single healthy whole-disk rpool on boot.

Before capture, release the provisioning lease with ipadm delete-addr -r net0/v4.
Keep the net0 interface itself. The first boot starts a new DHCP request.
For a static-only ConfigDrive network, remove net0/v4 before configuring
the address in user-data. The first-boot service waits for local ZFS mounts.

Solaris 10 requires an amd64 Python 3.9+ runtime at /usr/bin/python3 and
a trusted COM2 serial socket. Use i440FX/SeaBIOS, E1000 and ICH9 AHCI at
PCI slot 4. Only the verified single-vdev whole Solaris partition with a
standard 512-byte SMI label is eligible for automatic root expansion.
Keep a backup before increasing the virtual disk size.
