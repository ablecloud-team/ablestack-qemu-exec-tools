#!/usr/bin/python3
# SPDX-License-Identifier: Apache-2.0
"""Bind a manual source stop and the peer's promotion to one protection generation."""
import fcntl
import json
import os
from pathlib import Path
import sys
import time
import uuid
from xml.etree import ElementTree

import xcolo_incident as incident


def ensure_stopped(vm, identity):
    for arg, target in [('--name', vm), ('--uuid', identity)]:
        active = incident.virsh('list', arg)
        if not incident.succeeded(active) or target in active.stdout.split():
            raise ValueError('source_stop_unconfirmed')


def prepare(vm, secondary, generation, primary_xml):
    if (vm == secondary or not incident.VM_NAME.fullmatch(secondary)
            or not incident.GENERATION.fullmatch(generation)
            or not generation.startswith('protect-' + vm + '-')):
        raise ValueError('invalid_promotion_generation')
    root = ElementTree.parse(primary_xml).getroot()
    if root.findtext('name') != vm or not os.access(incident.HOOK, os.X_OK):
        raise ValueError('source_identity_or_hook_unconfirmed')
    identity = str(uuid.UUID(root.findtext('uuid')))
    ensure_stopped(vm, identity)
    path = incident.state_path(vm)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (path.parent / (vm + '.lock')).open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        prior = incident.read_record(path)
        if prior and (prior.get('generation') != generation or prior.get('vm_uuid') != identity
                      or prior.get('boot_id') != incident.boot_id()):
            raise ValueError('source_generation_mismatch')
        if prior.get('fenced'):
            if prior.get('manual_secondary') != secondary:
                raise ValueError('another_fence_owns_source')
            record = prior
        else:
            if prior.get('plan', {}).get('phase') not in (None, *incident.PLAN_TERMINAL):
                raise ValueError('planned_operation_in_progress')
            host = prior.get('host_uuid')
            if not host:
                agent = Path('/etc/cloudstack/agent/agent.properties')
                host = next((x[5:].strip() for x in agent.read_text().splitlines() if x.startswith('guid=')), '')
            record = dict(generation=generation, vm_uuid=identity, host_uuid=str(uuid.UUID(host)),
                          boot_id=incident.boot_id(), stopped_at=int(time.time()), fenced=True,
                          fence_id=str(uuid.uuid4()), operation_id=str(uuid.uuid4()),
                          manual_secondary=secondary, stop_reason='manual_stop_verified')
            incident.write_record(path, record)
    # Recheck outside the lock: a racing libvirt start must finish or be vetoed by the hook.
    ensure_stopped(vm, identity)
    fence = incident.fence_evidence(vm, record, record)
    fence.update(method='manual_block', state='manual_stopped_fenced')
    return dict(source_vm=vm, secondary_vm=secondary, secondary_uuid=identity,
                source_host_uuid=record['host_uuid'], generation=generation,
                operation_id=record['operation_id'], fence=fence)


def verify(vm, secondary, generation, identity, receipt, source):
    if not source.get('fenced') or source.get('manual_secondary') != secondary:
        raise ValueError('source_fence_missing')
    if (not generation or generation != source.get('generation')
            or receipt.get('generation') != generation):
        raise ValueError('promotion_generation_mismatch')
    if (receipt.get('source_vm') != vm or receipt.get('secondary_vm') != secondary
            or receipt.get('secondary_uuid') != identity or source.get('vm_uuid') != identity
            or receipt.get('source_host_uuid') != source.get('host_uuid')):
        raise ValueError('promotion_identity_mismatch')
    if receipt.get('promotion_state') != 'promoted' or not receipt.get('secondary_process'):
        raise ValueError('promotion_unconfirmed')
    if not source.get('operation_id') or receipt.get('operation_id') != source['operation_id']:
        raise ValueError('promotion_operation_mismatch')
    expected = incident.fence_evidence(vm, source, source)
    expected.update(method='manual_block', state='manual_stopped_fenced')
    expected.pop('observed_at')
    if any(receipt.get('fence', {}).get(key) != val for key, val in expected.items()):
        raise ValueError('promotion_fence_mismatch')


if __name__ == '__main__':
    try:
        action, vm, secondary, generation, arg = sys.argv[1:]
        if action == 'prepare':
            print(json.dumps(prepare(vm, secondary, generation, arg), separators=(',', ':')))
        elif action == 'verify':
            verify(vm, secondary, generation, arg, json.load(sys.stdin),
                   incident.read_record(incident.state_path(vm)))
            ensure_stopped(vm, arg)
        else:
            raise ValueError('invalid_action')
    except (ValueError, KeyError, TypeError, OSError, AttributeError, ElementTree.ParseError) as error:
        print(str(error) if type(error) is ValueError and str(error).isidentifier() else 'invalid_promotion_evidence')
        sys.exit(1)
