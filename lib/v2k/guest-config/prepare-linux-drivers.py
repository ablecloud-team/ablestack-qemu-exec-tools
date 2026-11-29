#!/usr/bin/env python3
# Copyright 2026 ABLECLOUD. Licensed under the Apache License, Version 2.0.
"""Run inside the isolated offline guest, never activate guest LVM on the host."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

BASE = Path('/var/lib/ablestack-v2k/guest-config')
MODULES = ['ahci', 'virtio_pci', 'virtio_scsi', 'virtio_blk', 'sd_mod', 'dm_mod']


def run(*args):
    result = subprocess.run(args, capture_output=True, text=True, timeout=240)
    if result.returncode:
        raise RuntimeError('INITRAMFS_PREPARATION_FAILED: ' + args[0] + ': ' + result.stderr[-800:])
    return result.stdout


def verify_modules(kernel, listing):
    for module in MODULES:
        # Older kmod prints a name header before the builtin marker even when
        # a single output field was requested.
        filename = run('modinfo', '-k', kernel, '-F', 'filename', module).strip().splitlines()[-1]
        # Module aliases normalize '-' and '_'; archive filenames need not.
        expected = Path(filename).name.split('.ko', 1)[0] + '.ko'
        if filename != '(builtin)' and expected not in listing:
            raise ValueError('INITRAMFS_MODULE_MISSING: ' + module + ' (' + filename + ')')


def prepare_rocky_initramfs(kernel, image):
    # Keep LVM support carried by the source image. Minimal guests that do not
    # use LVM may have neither the tool nor the dracut module installed.
    previous = run('lsinitrd', '-m', image).split() if Path(image).is_file() else []
    require_lvm = 'lvm' in previous or shutil.which('lvm') is not None
    modules = ['--add', 'lvm'] if require_lvm else []
    run('dracut', '--force', '--no-hostonly', *modules, '--add-drivers',
        ' '.join(MODULES), image, kernel)
    if require_lvm and 'lvm' not in run('lsinitrd', '-m', image).split():
        raise ValueError('INITRAMFS_LVM_MISSING')
    return run('lsinitrd', image)


def main(registration_controller_hash=None):
    if registration_controller_hash:
        os_id = next(
            (line.split('=', 1)[1].strip().strip('"').strip("'")
             for line in Path('/etc/os-release').read_text().splitlines()
             if line.startswith('ID=')),
            None,
        )
        controller_hash = registration_controller_hash
        target = BASE.parent / 'registration-boot-preparation.json'
    else:
        plan = json.loads((BASE / 'plan.json').read_text())
        controller = json.loads((BASE / 'controller-plan.json').read_text())
        controller_hash = plan['controller_plan_hash']
        if plan['os'] != 'linux' or controller['hash'] != controller_hash or not all(
                disk['target']['bus'] in ['sata', 'scsi'] for disk in controller['disks']):
            raise ValueError('INITRAMFS_CONTROLLER_UNSUPPORTED')
        os_id = plan['os_id']
        target = BASE / 'driver-preparation.json'
    if os_id not in ('ubuntu', 'rocky'):
        raise ValueError('INITRAMFS_GUEST_UNSUPPORTED')
    kernels = sorted(p.name for p in Path('/lib/modules').iterdir()
                     if p.is_dir() and Path('/boot/vmlinuz-' + p.name).is_file())
    if not kernels:
        raise ValueError('INITRAMFS_KERNEL_REQUIRED')
    evidence = []
    for kernel in kernels:
        if os_id == 'rocky':
            image = '/boot/initramfs-' + kernel + '.img'
            listing = prepare_rocky_initramfs(kernel, image)
        else:
            # Explicit modules survive later kernel updates as part of this clone.
            modules = Path('/etc/initramfs-tools/modules')
            previous = modules.read_text() if modules.exists() else ''
            missing = [m for m in MODULES if m not in previous.splitlines()]
            if missing:
                modules.write_text(previous.rstrip() + '\n' + '\n'.join(missing) + '\n')
            image = '/boot/initrd.img-' + kernel
            run('update-initramfs', '-u', '-k', kernel)
            listing = run('lsinitramfs', image)
        verify_modules(kernel, listing)
        evidence.append({'kernel': kernel, 'image': image, 'modules': MODULES,
                         'sha256': hashlib.sha256(Path(image).read_bytes()).hexdigest()})
    report = {'version': 1, 'status': 'VERIFIED', 'controller_plan_hash': controller_hash,
              'kernels': evidence, 'adapter': 'isolated-guest-initramfs-v1'}
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    temporary = target.with_suffix('.new')
    with temporary.open('w') as stream:
        os.chmod(temporary, 0o600)
        json.dump(report, stream, sort_keys=True)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temporary, target)


if __name__ == '__main__':
    main(sys.argv[1] if len(sys.argv) == 2 else None)
