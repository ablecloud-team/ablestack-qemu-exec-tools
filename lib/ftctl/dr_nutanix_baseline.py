#!/usr/bin/env python3
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements. See the NOTICE file
# distributed with this work for additional information.
"""Keep the Nutanix source baseline and the mutable target disk set correlated."""

import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

from dr_checkpoint import CheckpointError, digest, request_from_map
from dr_checkpoint_store import FILE_CHECKPOINT_LOCK_WAIT_SECONDS, Store, storage_lock


STATE_KEY = "ftctl-dr-nutanix-baseline-v1"
ALIGNMENT = 512
PATCH_BYTES = 8 * 1024**2


def load(path):
    return json.loads(Path(path).read_text())


def validate_extents(extents, size):
    if not isinstance(extents, list):
        raise ValueError("changed regions must be an array")
    end = 0
    for extent in extents:
        if not isinstance(extent, dict):
            raise ValueError("invalid region")
        start, length = extent.get("offset"), extent.get("length")
        if (type(start) is not int or type(length) is not int or length <= 0
                or start < end or start % ALIGNMENT or length % ALIGNMENT or start + length > size
                or extent.get("type") not in {"regular", "zero", "zeroed", "hole"}):
            raise ValueError("overlapping, unaligned, or unavailable changed region")
        end = start + length
    return extents


def transfer(args, timeout):
    result = subprocess.run(args, capture_output=True, text=True, timeout=timeout, check=False)
    if result.returncode:
        raise CheckpointError(f"DR_NUTANIX_TARGET_TRANSFER_FAILED: {args[0]} exited {result.returncode}")


def full_copy(row, timeout):
    source, target, fmt = row["source"], row["target"], row["format"]
    transfer(["qemu-img", "convert", "-n", "-S", "0", "-f", "raw", "-O", fmt, source, target], timeout)
    transfer(["qemu-img", "compare", "-q", "-f", "raw", "-F", fmt, source, target], timeout)


def patch(row, work, timeout, check):
    source, target, fmt = row["source"], row["target"], row["format"]
    written = 0
    with Path(source).open("rb") as reader, tempfile.TemporaryDirectory(dir=work) as directory:
        chunk, readback = Path(directory) / "chunk", Path(directory) / "readback"
        if re.search(r"[\s'\"\\]", str(chunk)):
            raise CheckpointError("DR_NUTANIX_TARGET_TRANSFER_FAILED: invalid work directory")
        for extent in row["extents"]:
            offset = extent["offset"]
            remaining = extent["length"]
            while remaining:
                check()
                count = min(remaining, PATCH_BYTES)
                reader.seek(offset)
                data = reader.read(count)
                if len(data) != count:
                    raise CheckpointError("DR_NUTANIX_TARGET_TRANSFER_FAILED: truncated snapshot extent")
                chunk.write_bytes(data)
                transfer(["qemu-io", "-f", fmt, "-c", f"write -q -s {chunk} {offset} {count}",
                          "-c", "flush", target], timeout)
                transfer(["qemu-img", "dd", "-f", fmt, "-O", "raw", f"bs={ALIGNMENT}",
                          f"skip={offset // ALIGNMENT}", f"count={(offset + count) // ALIGNMENT}",
                          f"if={target}", f"of={readback}"], timeout)
                if readback.read_bytes() != data:
                    raise CheckpointError("DR_NUTANIX_TARGET_TRANSFER_FAILED: target extent readback mismatch")
                written += count
                offset += count
                remaining -= count
    return written


def validate_candidate(contract, candidate):
    if (candidate.get("targetIdentity") != digest(contract["disks"])
            or candidate.get("checkpointRef") != contract["checkpointRef"]
            or candidate.get("sequence") != contract["checkpointSequence"]
            or candidate.get("run") != contract["producerRunUuid"]):
        raise CheckpointError("DR_NUTANIX_BASELINE_IDENTITY_MISMATCH")
    snapshot = candidate.get("snapshot", {})
    if any(not isinstance(snapshot.get(key), str) or not snapshot[key] for key in ("uuid", "name", "vm")):
        raise CheckpointError("DR_NUTANIX_BASELINE_IDENTITY_MISMATCH")


def pending_matches(state, candidate):
    return bool(state and state.get("pending") == candidate)


def fence_cutover(store, contract):
    """Block later writers using the same shared lock as Nutanix apply and publication."""
    state = store.record(STATE_KEY) or {}
    ref = contract["checkpointRef"]
    cutover = state.get("cutoverRef")
    if cutover is not None and cutover != ref:
        raise CheckpointError("DR_NUTANIX_CUTOVER_CHECKPOINT_CONFLICT")
    if cutover is None:
        state["cutoverRef"] = ref
        store.record(STATE_KEY, state)


def check_source_writer(state):
    if state.get("cutoverRef"):
        raise CheckpointError("DR_NUTANIX_CUTOVER_WRITER_FENCED")


def apply(contract, candidate, expected, rows, mode, work, timeout):
    validate_candidate(contract, candidate)
    store = Store(contract)
    changed_bytes = 0
    with storage_lock(contract, wait_seconds=FILE_CHECKPOINT_LOCK_WAIT_SECONDS) as check:
        state = store.record(STATE_KEY) or {}
        check_source_writer(state)
        last = state.get("baseline")
        pending = state.get("pending")
        if ((last and last["sequence"] >= candidate["sequence"])
                or (pending and pending["sequence"] >= candidate["sequence"] and (pending != candidate or pending.get("canceled")))):
            raise CheckpointError("DR_NUTANIX_WRITE_GENERATION_STALE")
        if mode == "incremental" and (pending or not last or digest(last) != expected):
            raise CheckpointError("DR_NUTANIX_WRITE_GENERATION_STALE")
        if any(Path(row["source"]).stat().st_size != row["size"] for row in rows):
            raise CheckpointError("DR_NUTANIX_DISK_MAPPING_INVALID")
        if mode == "incremental":
            for row in rows:
                validate_extents(row["extents"], row["size"])
        check()
        pending_state = {"baseline": last, "pending": candidate, "transferCompleted": False}
        store.record(STATE_KEY, pending_state)
        for row in rows:
            check()
            if mode == "incremental":
                changed_bytes += patch(row, work, timeout, check)
            else:
                full_copy(row, timeout)
        check()
        pending_state["transferCompleted"] = True
        store.record(STATE_KEY, pending_state)
    return changed_bytes


def confirm_for_publication(store, contract, candidate, committed=None):
    """Called with the target storage lock held by the checkpoint publisher."""
    validate_candidate(contract, candidate)
    state = store.record(STATE_KEY) or {}
    check_source_writer(state)
    if pending_matches(state, candidate):
        if state.get("transferCompleted") is not True:
            raise CheckpointError("DR_NUTANIX_TRANSFER_EVIDENCE_INCOMPLETE")
        return True
    saved = state.get("baseline") if state else None
    if committed and saved and saved.get("proofSha256") == committed["manifestSha256"]:
        return False
    if committed and saved and saved["sequence"] > candidate["sequence"]:
        return False
    raise CheckpointError("DR_NUTANIX_WRITE_GENERATION_STALE")


def commit_baseline(store, candidate, proof):
    store.record(STATE_KEY, {"baseline": dict(candidate, proofSha256=proof["manifestSha256"]), "pending": None})


def main(argv):
    operation, plan, run, seq, mapping, *args = argv
    contract = request_from_map(plan, run, int(seq), load(mapping))
    if operation == "get":
        store = Store(contract)
        state = store.record(STATE_KEY) or {}
        state["targetIdentity"] = digest(contract["disks"])
        # A previously deployed target may not have a baseline record yet.
        if state.get("baseline"):
            state["baselineIdentity"] = digest(state["baseline"])
        print(json.dumps(state))
    elif operation == "cancel":
        snapshot, = args
        store = Store(contract)
        with storage_lock(contract, wait_seconds=FILE_CHECKPOINT_LOCK_WAIT_SECONDS) as check:
            state = store.record(STATE_KEY) or {}
            saved = state.get("baseline") or {}
            if saved.get("snapshot", {}).get("uuid") == snapshot:
                print("retain")
            else:
                pending = state.get("pending") or {}
                if pending.get("run") == run and pending.get("sequence") == int(seq):
                    check()
                    pending["canceled"] = True
                    store.record(STATE_KEY, state)
                print("remove")
    elif operation == "apply":
        candidate, expected, rows, mode, work, timeout = args
        print(apply(contract, load(candidate), expected, load(rows), mode, work, int(timeout)))
    else:
        raise ValueError("unsupported baseline command")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (OSError, ValueError, KeyError, TypeError, CheckpointError, subprocess.TimeoutExpired) as error:
        print(str(error), file=sys.stderr)
        sys.exit(134)
