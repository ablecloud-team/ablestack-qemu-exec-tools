# FT cold failback retention

The managed cold-cutback path journals the operation before replacing the original file. The journal records the original inode, operation and VM UUIDs, planned targets, boot definition and protection generation. Sealing requires confirmed reprotection and all original backup files. Incomplete or mixed-format sets stay protected.

Cloud sends a trusted request to failback-retention with the registered VM UUID, action, age threshold in days and count of recent sets. Archive and expiry include registered FT peer URIs. Archive requires the UUID of an active GFS2 pool. The host owns path and inode validation and writes archive and expiry receipts.

The local artifact is removed after standalone image validation, content comparison, checksumming, a durable manifest and confirmation by another FT host. Live and persistent definitions, snapshot documents, QMP disk graphs, backing files and open descriptors gate removal. Expiry uses both the age threshold and the minimum recent count and preserves paused or pinned sets. Restore creates an independent volume in an approved pool, using the existing FT copy contract.

Legacy files that lack an authoritative journal remain outside automatic deletion. RBD snapshots and planned FT snapshots retain their respective lifecycle. The management workflow integrates #143.

The host probes actual GFS2 mounts before policy activation. Cold failback checks the full QCOW2 allocation budget for the local staging directory, destination filesystems and standby scratch space before quiescing the guest. A completed retry seals the original generation's journal. QCOW2 NVRAM remains part of the archived set and is excluded from individual disk imports.

Managed live cutback records and copies the stopped original QCOW2 set before opening the original disks for writes. The promoted guest keeps serving during this capture. A retry for the same generation reuses the verified pre-cutback members. Raw and mixed live sets require storage-native retention and are excluded from this QCOW2 archive policy.
