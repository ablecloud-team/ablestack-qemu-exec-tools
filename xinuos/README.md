# Xinuos installation preflight

This development medium checks the native 32-bit guest and reports its
disk layout. Run sh install-unixware.sh --check on UnixWare 7 or
sh install-openserver.sh --check on OpenServer 6. With --install the
inspector is installed under /opt/ablestack/xinuos. It never changes disk
labels or starts a network service. This is not a production guest agent.

On UnixWare and OpenServer --install also registers an rc2 hook for the offline
32 to 40 GiB lab transition. Check /opt/ablestack/xinuos/growth.log.
This requires the offline label step and working VxFS resize support.
