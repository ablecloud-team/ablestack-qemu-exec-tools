# ABLESTACK Tools for OmniOS

One offline amd64 ISO for r151054r LTS, r151058 and r151060.
Use the official OmniOS cloud image with Python 3, glib2, cloud-init,
a dedicated COM2 (/dev/term/b) and the Mold OmniOS guest type.
Check the ISO digest against the release manifest before mounting.
From the Rock Ridge mount run `sudo /bin/sh ./install-omnios.sh`.
Check `svcs -p application/ablestack-agent`. The agent starts at boot.
Host clock correction requires the corresponding Mold KVM agent.
The optional worker is disabled until a root-owned
/usr/local/etc/ablestack-worker.json is provisioned and the
application/ablestack-worker service enabled. Only its child is managed.

Each version directory contains the unmodified QEMU guest agent and
license from the official OmniOS extra repository. Package source and
build recipes are available from https://github.com/omniosorg/omnios-extra .
