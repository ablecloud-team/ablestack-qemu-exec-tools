#!/usr/bin/env python3
# Licensed to the Apache Software Foundation (ASF) under one
# or more contributor license agreements. See the NOTICE file
# distributed with this work for additional information.
"""Shared checkpoint leases, retention preview and checkpoint set cleanup."""
import contextlib
import concurrent.futures
import fcntl
import json
import os
from pathlib import Path
import threading
import time

from dr_rbd_snapshot import RbdSnapshot, metadata_key, owner as snapshot_owner
import uuid


FILE_CHECKPOINT_LOCK_WAIT_SECONDS = 60


@contextlib.contextmanager
def storage_lock(contract, *, wait_seconds=0, rbd_wait_seconds=0):
    """One plan lock on the target storage, including across worker hosts."""
    from dr_checkpoint import digest, CheckpointError
    first = contract["disks"][0]
    if first["provider"] == "FILE":
        root = Path(first["storageRoot"]).resolve() / ".ftctl-dr-checkpoints" / contract["planUuid"]
        root.mkdir(parents=True, exist_ok=True)
        with (root / "retention.lock").open("a+") as handle:
            deadline = time.monotonic() + wait_seconds
            while True:
                try:
                    fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError as exc:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        raise CheckpointError("DR_CHECKPOINT_BUSY: shared storage operation in progress") from exc
                    time.sleep(min(0.2, remaining))
            yield lambda: None
        return
    import rados
    cluster = rados.Rados(conffile="")
    cluster.connect(timeout=10)
    io = cluster.open_ioctx(first["canonicalLocator"][4:].split("/", 1)[0])
    key = "ftctl-dr-checkpoint-lock-" + digest(contract["planUuid"])[:32]
    cookie = str(uuid.uuid4())
    stopped = threading.Event()
    lost = []
    def renew():
        while not stopped.wait(10):
            try:
                io.lock_exclusive(key, "retention", cookie, duration=60, flags=1)
            except Exception as exc:
                lost.append(exc)
                return
    def check():
        if lost:
            raise CheckpointError("DR_CHECKPOINT_LEASE_LOST")
    acquired = False
    thread = None
    try:
        # Publication and clone creation share this plan lock. Only wait at
        # acquisition: never replay the protected operation, or steal a lease.
        deadline = time.monotonic() + rbd_wait_seconds
        while True:
            try:
                io.lock_exclusive(key, "retention", cookie, duration=60)
                break
            except rados.ObjectBusy as exc:
                if not rbd_wait_seconds:
                    raise
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise CheckpointError("DR_CHECKPOINT_BUSY: RBD checkpoint lock wait expired") from exc
                time.sleep(min(0.2, remaining))
        acquired = True
        thread = threading.Thread(target=renew, daemon=True)
        thread.start()
        yield check
        check()
    finally:
        stopped.set()
        if thread:
            thread.join(timeout=15)
        if acquired and not lost:
            io.unlock(key, "retention", cookie)
        io.close()
        cluster.shutdown()


@contextlib.contextmanager
def overlay_guard(backing, output):
    from dr_checkpoint import atomic_json, digest
    backing, output = Path(backing).resolve(), Path(output).resolve()
    parts = backing.parts
    if ".ftctl-dr-checkpoints" not in parts:
        yield
        return
    index = parts.index(".ftctl-dr-checkpoints")
    root = Path(*parts[:index])
    plan = parts[index + 1]
    contract = {"planUuid": plan, "disks": [{"provider": "FILE", "storageRoot": str(root)}]}
    with storage_lock(contract, wait_seconds=FILE_CHECKPOINT_LOCK_WAIT_SECONDS):
        if not backing.is_file():
            raise RuntimeError("DR_CHECKPOINT_ARTIFACT_MISSING")
        atomic_json(root / ".ftctl-dr-checkpoints" / plan / "pins" / (digest(str(output)) + ".json"),
                    {"backing": str(backing), "output": str(output)})
        yield


class Store:
    def __init__(self, request):
        from dr_checkpoint import Backend, CheckpointError
        import re
        if not re.fullmatch(r"[A-Za-z0-9_-]+", str(request.get("planUuid", ""))):
            raise CheckpointError("DR_CHECKPOINT_PLAN_INVALID")
        self.images = {}
        self.children = {}
        self.meta = None
        self.retention_index = None
        self.request = request
        self.contract = {"planUuid": request["planUuid"], "disks": request["disks"]}
        self.backend = Backend()
        self.first = request["disks"][0]
        self.file = self.first["provider"] == "FILE"
        if self.file:
            self.root = Path(self.first["storageRoot"]).resolve() / ".ftctl-dr-checkpoints" / request["planUuid"]
        else:
            self.image = self.first["canonicalLocator"][4:]

    def record(self, key, value=None):
        from dr_checkpoint import atomic_json, command
        if self.file:
            path = self.root / (key + ".json")
            if value is not None:
                atomic_json(path, value)
            return json.loads(path.read_text()) if path.exists() else None
        if self.retention_index is not None:
            if value is not None:
                self.retention_index.image.metadata_set(key, json.dumps(value, separators=(",", ":")))
                return value
            raw = self.retention_index.metadata(key)
            return json.loads(raw) if raw is not None else None
        if value is not None:
            command("rbd", "image-meta", "set", self.image, key, json.dumps(value, separators=(",", ":")))
            if self.meta is not None:
                self.meta[key] = json.dumps(value)
            return value
        if self.meta is None:
            self.meta = json.loads(command("rbd", "image-meta", "list", self.image, "--format", "json") or "{}")
        return json.loads(self.meta[key]) if key in self.meta else None

    def proofs(self):
        from dr_checkpoint import command
        if self.file:
            return [json.loads(p.read_text()) for p in self.root.glob("ftctl-dr-set-*.json")]
        if self.meta is None:
            self.meta = json.loads(command("rbd", "image-meta", "list", self.image, "--format", "json") or "{}")
        return [json.loads(v) for k, v in self.meta.items() if k.startswith("ftctl-dr-set-")]

    def proof(self, ref):
        from dr_checkpoint import digest
        return self.record("ftctl-dr-set-" + digest(ref)[:32])

    def gc_key(self, ref):
        from dr_checkpoint import digest
        return "ftctl-dr-gc-" + digest(ref)[:32]

    def validate(self, proof):
        from dr_checkpoint import digest, CheckpointError
        value = dict(proof)
        supplied = value.pop("manifestSha256", None)
        contract = proof["contract"]
        expected = {(d["provider"], d["canonicalLocator"]) for d in self.request["disks"]}
        actual = {(d["provider"], d["canonicalLocator"]) for d in contract["disks"]}
        if supplied != digest(value) or contract["planUuid"] != self.request["planUuid"] or actual != expected:
            raise CheckpointError("DR_CHECKPOINT_OWNERSHIP_UNPROVEN")
        if len(proof["records"]) != len(contract["disks"]):
            raise CheckpointError("DR_CHECKPOINT_SET_INCOMPLETE")
        # Validate every disk before the first destructive operation, including retries.
        disks = {d["device"]: d for d in contract["disks"]}
        if len(disks) != len(contract["disks"]) or {r["device"] for r in proof["records"]} != set(disks):
            raise CheckpointError("DR_CHECKPOINT_SET_INCOMPLETE")
        for record in proof["records"]:
            disk = disks[record["device"]]
            if any(record.get(k) != disk.get(k) for k in ("provider", "canonicalLocator", "storageRoot")):
                raise CheckpointError("DR_CHECKPOINT_OWNERSHIP_UNPROVEN")
            if self.file:
                path = Path(record["checkpointPath"]).resolve()
                metadata = Path(record["metadataPath"]).resolve()
                expected = self.root / str(contract["checkpointSequence"]) / path.name
                if path != expected or path.suffix != ".qcow2" or metadata.parent != path.parent or metadata.suffix != ".json":
                    raise CheckpointError("DR_CHECKPOINT_PATH_INVALID")
            else:
                import hashlib
                key = hashlib.sha256((contract["planUuid"] + ":" + contract["checkpointRef"] + ":" + disk["device"]).encode()).hexdigest()[:32]
                if record["snapshot"] != disk["canonicalLocator"][4:] + "@ftctl-dr-seal-" + key:
                    raise CheckpointError("DR_CHECKPOINT_OWNERSHIP_UNPROVEN")

    def validate_rbd_owner(self, contract, record, image, snap, found, info, meta):
        from dr_checkpoint import command, CheckpointError
        if not hasattr(self, "cluster_fsid"):
            self.cluster_fsid = command("ceph", "fsid")
        expected = dict(snapshot_owner(contract["planUuid"], contract["checkpointRef"], record["device"],
                                       contract["checkpointSequence"], "checkpoint"),
                        image=image, imageId=info.get("id"), snapshot=snap, snapshotId=found.get("id"),
                        clusterFsid=self.cluster_fsid)
        stored = json.loads(self.snapshot_meta(image, meta, metadata_key(snap)) or "null")
        if not expected["imageId"] or type(expected["snapshotId"]) is not int or not self.cluster_fsid \
                or record["snapshotOwnership"] != expected or stored != expected:
            raise CheckpointError("DR_CHECKPOINT_OWNERSHIP_UNPROVEN")

    def snapshot_meta(self, image, meta, key):
        if image == self.image and self.retention_index is not None:
            return self.retention_index.metadata(key)
        return meta.get(key)

    def inspect(self, proof):
        from dr_checkpoint import command
        self.validate(proof)
        contract = proof["contract"]
        journal = self.record(self.gc_key(contract["checkpointRef"])) or {}
        entry = {"checkpointRef": contract["checkpointRef"], "sequence": contract["checkpointSequence"],
                 "producerRunUuid": contract["producerRunUuid"], "manifestSha256": proof["manifestSha256"],
                 "state": journal.get("state", "COMMITTED"), "logicalBytes": 0,
                 "allocatedBytes": 0 if self.file else None, "createdEpoch": proof.get("createdEpoch", 0),
                 "protectedReasons": [], "disks": [], "completedDevices": journal.get("completed", [])}
        for record in proof["records"]:
            locator = record.get("checkpointPath") or record.get("snapshot")
            disk = {"device": record["device"], "locator": locator}
            if self.file and record["metadata"].get("copyStats"):
                disk["copyStats"] = record["metadata"]["copyStats"]
            entry["disks"].append(disk)
            if entry["state"] == "DELETED" or record["device"] in entry["completedDevices"]:
                continue
            try:
                if self.file and entry["state"] != "DELETING":
                    # Cleanup requires ownership evidence, not a full boot/image-health
                    # scan of every historical disk. Damaged owned data stays removable.
                    from dr_checkpoint import digest
                    metadata = json.loads(Path(record["metadataPath"]).read_text())
                    value = dict(metadata)
                    supplied = value.pop("contractSha256", None)
                    expected = {"planUuid": contract["planUuid"], "checkpointSequence": contract["checkpointSequence"],
                                "checkpointRef": contract["checkpointRef"], "device": record["device"],
                                "sourcePath": record["canonicalLocator"][5:]}
                    if metadata != record["metadata"] or supplied != digest(value) or any(metadata.get(k) != v for k,v in expected.items()):
                        raise RuntimeError("DR_CHECKPOINT_OWNERSHIP_UNPROVEN")
                if self.file:
                    p = Path(record["checkpointPath"])
                    if not p.exists() and entry["state"] == "DELETING":
                        continue
                    stat = p.stat()
                    entry["allocatedBytes"] += stat.st_blocks * 512
                    entry["createdEpoch"] = max(entry["createdEpoch"], stat.st_mtime)
                    entry["logicalBytes"] += int(record.get("metadata", {}).get("virtualSize", stat.st_size))
                    for pin in (self.root / "pins").glob("*.json"):
                        item = json.loads(pin.read_text())
                        if item["backing"] == str(p.resolve()) and Path(item["output"]).exists():
                            entry["protectedReasons"].append("TEST_OVERLAY")
                else:
                    image = record["canonicalLocator"][4:]
                    if image not in self.images:
                        self.images[image] = (
                            json.loads(command("rbd", "info", image, "--format", "json")),
                            json.loads(command("rbd", "snap", "ls", image, "--format", "json")),
                            None if image == self.image and self.retention_index is not None else
                            json.loads(command("rbd", "image-meta", "list", image, "--format", "json") or "{}"))
                    info, snaps, meta = self.images[image]
                    snap = locator.rsplit("@", 1)[1]
                    found = next((x for x in snaps if x["name"] == snap), None)
                    if not found and entry["state"] == "DELETING":
                        continue
                    if not found or self.snapshot_meta(image, meta, snap) != contract["checkpointRef"]:
                        raise RuntimeError("DR_CHECKPOINT_OWNERSHIP_UNPROVEN")
                    if record.get("snapshotOwnership"):
                        self.validate_rbd_owner(contract, record, image, snap, found, info, meta)
                    else:
                        entry["protectedReasons"].append("RBD_OWNERSHIP_LEGACY")
                    entry["logicalBytes"] += int(info.get("size", 0))
                    if not entry["createdEpoch"] and found.get("timestamp"):
                        import datetime
                        try:
                            stamp = datetime.datetime.fromisoformat(found["timestamp"].replace("Z", "+00:00"))
                        except ValueError:
                            stamp = datetime.datetime.strptime(found["timestamp"], "%a %b %d %H:%M:%S %Y")
                        entry["createdEpoch"] = stamp.timestamp()
                    if locator not in self.children:
                        self.children[locator] = json.loads(command("rbd", "children", locator, "--format", "json") or "[]")
                    children = self.children[locator]
                    if isinstance(children, Exception):
                        raise children
                    if children:
                        entry["protectedReasons"].append("RBD_CLONE")
            except Exception as exc:
                entry["protectedReasons"].append("ARTIFACT_UNVERIFIED")
                entry["error"] = str(exc)[:500]
        return entry

    def preview(self, detached=False):
        from dr_checkpoint import CheckpointError
        count = self.request.get("keepCount", 5)
        days = self.request.get("keepDays", 0)
        minimum_count = 0 if detached else 2
        if type(count) is not int or count < minimum_count or count > 10000 or type(days) is not int or days < 0 or days > 36500:
            raise CheckpointError("DR_CHECKPOINT_POLICY_INVALID")
        proofs = self.proofs()
        if not self.file:
            from dr_checkpoint import command
            for proof in proofs:
                self.validate(proof)
            locators = {r["snapshot"] for p in proofs for r in p["records"]}
            def children(locator):
                try:
                    return locator, json.loads(command("rbd", "children", locator, "--format", "json") or "[]")
                except Exception as exc:
                    return locator, exc
            with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
                self.children = dict(pool.map(children, locators))
        if self.file:
            # Bound metadata/stat concurrency on shared storage.
            with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
                pairs = list(zip(proofs, pool.map(self.inspect, proofs)))
        else:
            pairs = [(p, self.inspect(p)) for p in proofs]
        live = sorted([e for p,e in pairs if e["state"] != "DELETED"],
                      key=lambda e: (e["createdEpoch"], e["sequence"]), reverse=True)
        protected = set(self.request.get("protectedRefs", []))
        for i, entry in enumerate(live):
            if i < count:
                entry["protectedReasons"].append("RETENTION_COUNT")
            if days and (not entry["createdEpoch"] or entry["createdEpoch"] >= time.time() - days * 86400):
                entry["protectedReasons"].append("RETENTION_AGE")
            if entry["checkpointRef"] in protected:
                entry["protectedReasons"].append("ACTIVE_REFERENCE")
            entry["eligible"] = not entry["protectedReasons"]
        return pairs

    def delete(self, proof, entry, check):
        scope = contextlib.nullcontext(self.retention_index) if self.retention_index else RetentionIndex(self)
        with scope as index, index.update(entry["checkpointRef"]):
            return self.delete_artifacts(proof, entry, check)

    def delete_artifacts(self, proof, entry, check):
        from dr_checkpoint import CheckpointError, command
        if entry["state"] == "DELETED":
            return entry
        if entry["protectedReasons"]:
            raise CheckpointError("DR_CHECKPOINT_PROTECTED: " + ",".join(entry["protectedReasons"]))
        journal = {"state": "DELETING", "manifestSha256": proof["manifestSha256"],
                   "completed": list(entry["completedDevices"]), "reason": self.request["reason"]}
        key = self.gc_key(entry["checkpointRef"])
        self.record(key, journal)
        try:
            for record in proof["records"]:
                if record["device"] in journal["completed"]:
                    continue
                check()
                if self.file:
                    path = Path(record["checkpointPath"]).resolve()
                    expected = self.root / str(proof["contract"]["checkpointSequence"]) / path.name
                    if path != expected or not path.name.endswith(".qcow2"):
                        raise CheckpointError("DR_CHECKPOINT_PATH_INVALID")
                    if path.exists():
                        path.unlink()
                    metadata = Path(record["metadataPath"]).resolve()
                    if metadata.parent != path.parent:
                        raise CheckpointError("DR_CHECKPOINT_PATH_INVALID")
                    metadata.unlink(missing_ok=True)
                else:
                    # Recheck current Ceph IDs even when retrying an interrupted deletion.
                    image, snap = record["snapshot"].rsplit("@", 1)
                    ownership = record.get("snapshotOwnership")
                    if not ownership:
                        raise CheckpointError("DR_CHECKPOINT_OWNERSHIP_UNPROVEN")
                    contract = proof["contract"]
                    expected = snapshot_owner(contract["planUuid"], contract["checkpointRef"], record["device"],
                                              contract["checkpointSequence"], "checkpoint")
                    if any(ownership.get(key) != value for key, value in expected.items()):
                        raise CheckpointError("DR_CHECKPOINT_OWNERSHIP_UNPROVEN")
                    RbdSnapshot(command).prune(image, snap, ownership, check)
                journal["completed"].append(record["device"])
                self.record(key, journal)
            journal["state"] = "DELETED"
            self.record(key, journal)
            return dict(entry, state="DELETED")
        except Exception as exc:
            journal["error"] = str(exc)[:500]
            self.record(key, journal)
            raise


def automatic_cleanup(store, pairs, attempt, check):
    from dr_checkpoint import CheckpointError
    key = "ftctl-dr-gc-automatic"
    sequence, budget = attempt["sequence"], attempt["budget"]
    receipt = store.record(key)
    if receipt and sequence < receipt["sequence"]:
        raise CheckpointError("DR_CHECKPOINT_AUTO_ATTEMPT_STALE")
    if receipt and sequence == receipt["sequence"]:
        if receipt["state"] == "COMPLETED":
            return receipt
    else:
        if receipt and receipt["state"] != "COMPLETED":
            raise CheckpointError("DR_CHECKPOINT_AUTO_ATTEMPT_PENDING")
        candidates = sorted(
            (entry for _, entry in pairs if entry["state"] != "DELETED" and entry["eligible"]),
            key=lambda entry: (entry["state"] != "DELETING", entry["createdEpoch"], entry["sequence"]))
        selected = [{field: entry[field] for field in ("checkpointRef", "manifestSha256")}
                    for entry in candidates[:budget]]
        retained = {}
        for _, entry in pairs:
            for reason in entry["protectedReasons"]:
                retained[reason] = retained.get(reason, 0) + 1
        receipt = {"sequence": sequence, "budget": budget, "state": "RUNNING",
                   "selected": selected, "retainedByReason": retained}
        check()
        store.record(key, receipt)

    by_ref = {entry["checkpointRef"]: (proof, entry) for proof, entry in pairs}
    results = []
    for item in receipt["selected"]:
        ref = item["checkpointRef"]
        if ref not in by_ref or by_ref[ref][0]["manifestSha256"] != item["manifestSha256"]:
            raise CheckpointError("DR_CHECKPOINT_AUTO_SELECTION_STALE")
        proof, entry = by_ref[ref]
        if entry["protectedReasons"]:
            results.append(dict(item, state="BLOCKED", reasons=entry["protectedReasons"]))
            continue
        entry.update(store.delete(proof, entry, check))
        entry["eligible"] = False
        results.append(dict(item, state=entry["state"]))
    receipt.update(state="COMPLETED", results=results)
    check()
    store.record(key, receipt)
    return receipt


RETENTION_PROTOCOL = 2
MAX_CLEANUP_SETS = 10
FILE_BATCH_BYTES = 64 * 1024 ** 3
BATCH_SECONDS = 25


def proof_identity(proof):
    contract = proof["contract"]
    return {"checkpointRef": contract["checkpointRef"], "manifestSha256": proof["manifestSha256"],
            "producerRunUuid": contract["producerRunUuid"], "sequence": contract["checkpointSequence"]}


class RetentionIndex:
    """Shared, sharded materialized view of immutable manifests and the deletion journal."""

    PREFIX = "ftctl-dr-retention-index-v1"
    SHARDS = 16
    REBUILD_SECONDS = 900

    def __init__(self, store):
        from dr_checkpoint import digest
        self.store = store
        self.scope = digest({"planUuid": store.contract["planUuid"],
                             "disks": sorted((d["provider"], d["canonicalLocator"], d.get("storageRoot") or "")
                                             for d in store.contract["disks"])})
        self.image = None
        self.resources = contextlib.ExitStack()

    def __enter__(self):
        if not self.store.file:
            import rados
            import rbd
            pool, image = self.store.image.split("/", 1)
            with contextlib.ExitStack() as resources:
                cluster = rados.Rados(conffile="")
                resources.callback(cluster.shutdown)
                cluster.connect(timeout=10)
                io = resources.enter_context(cluster.open_ioctx(pool))
                self.image = resources.enter_context(rbd.Image(io, image))
                self.resources = resources.pop_all()
        self.previous_index = self.store.retention_index
        self.store.retention_index = self
        return self

    def __exit__(self, *exc):
        self.store.retention_index = self.previous_index
        return self.resources.__exit__(*exc)

    def metadata(self, key):
        try:
            return self.image.metadata_get(key)
        except KeyError:
            return None

    def read(self, suffix):
        key = self.PREFIX + suffix
        try:
            if self.store.file:
                return json.loads((self.store.root / ".retention-index" / (key + ".json")).read_text())
            raw = self.metadata(key)
            return json.loads(raw) if raw is not None else None
        except (FileNotFoundError, UnicodeError, ValueError):
            return None

    def write(self, suffix, value):
        from dr_checkpoint import atomic_json
        key = self.PREFIX + suffix
        if self.store.file:
            atomic_json(self.store.root / ".retention-index" / (key + ".json"), value)
        else:
            self.image.metadata_set(key, json.dumps(value, sort_keys=True, separators=(",", ":")))

    def header(self):
        header = self.read("")
        if (isinstance(header, dict) and header.get("scope") == self.scope
                and isinstance(header.get("generation"), str)
                and type(header.get("rebuiltAt")) in (float, int)
                and time.time() - self.REBUILD_SECONDS <= header["rebuiltAt"] <= time.time()):
            return header
        return None

    def shard(self, ref):
        from dr_checkpoint import digest
        return "-" + str(int(digest(ref)[:8], 16) % self.SHARDS)

    def read_shard(self, header, suffix):
        from dr_checkpoint import digest
        shard = self.read(suffix)
        if isinstance(shard, dict) and shard.get("generation") == header["generation"]:
            rows = shard.get("rows")
            if isinstance(rows, dict) and shard.get("digest") == digest(rows):
                return rows
        return None

    def write_shard(self, header, suffix, rows):
        from dr_checkpoint import digest
        self.write(suffix, {"generation": header["generation"], "rows": rows, "digest": digest(rows)})

    def row(self, proof):
        ref = proof["contract"]["checkpointRef"]
        state = (self.store.record(self.store.gc_key(ref)) or {}).get("state", "COMMITTED")
        legacy = not self.store.file and any(not record.get("snapshotOwnership") for record in proof["records"])
        return dict(proof_identity(proof), createdEpoch=proof.get("createdEpoch", 0), state=state, legacy=legacy)

    def rebuild(self, check):
        from dr_checkpoint import CheckpointError
        header = {"scope": self.scope, "generation": str(uuid.uuid4()), "rebuiltAt": time.time(), "invalid": 0}
        shards = {"-" + str(n): {} for n in range(self.SHARDS)}
        for proof in self.store.proofs():
            try:
                self.store.validate(proof)
                row = self.row(proof)
                ref = row["checkpointRef"]
                shards[self.shard(ref)][ref] = row
            except (CheckpointError, KeyError, TypeError, ValueError):
                header["invalid"] += 1
        for suffix, rows in shards.items():
            check()
            self.write_shard(header, suffix, rows)
        check()
        # Publish the generation last. An interrupted rebuild cannot expose partial data.
        self.write("", header)
        return header, [row for rows in shards.values() for row in rows.values()]

    def load(self):
        header = self.header()
        if header is None:
            return None
        rows = []
        for shard in range(self.SHARDS):
            records = self.read_shard(header, "-" + str(shard))
            if records is None:
                return None
            rows.extend(records.values())
        return header, rows

    @contextlib.contextmanager
    def update(self, ref):
        header = self.header()
        suffix = self.shard(ref)
        rows = self.read_shard(header, suffix) if header else None
        if rows is None:
            # Missing, dirty and expired generations are reconstructed from the storage records.
            yield
            return
        # The caller holds the storage lock. Persist the invalidation before changing the
        # authoritative records so a crashed worker cannot leave a usable stale shard.
        self.write(suffix, {"generation": header["generation"], "dirty": True})
        try:
            yield
        finally:
            proof = self.store.proof(ref)
            if proof is not None:
                self.store.validate(proof)
                rows[ref] = self.row(proof)
            else:
                rows.pop(ref, None)
            self.write_shard(header, suffix, rows)


def retention_inventory(store, count, rows):
    """Only read authoritative manifests for the verified floor and selected/page rows."""
    from dr_checkpoint import VERIFIED_PUBLICATION_KEY
    rows = sorted(rows, key=lambda p: (p["createdEpoch"], p["sequence"], p["checkpointRef"]), reverse=True)
    keep = set()
    for row in rows:
        if row["state"] != "COMMITTED" or row["legacy"] or len(keep) >= count:
            continue
        proof = retained_proof(store, row)
        if proof is not None:
            entry = store.inspect(proof)
            if entry["state"] == "COMMITTED" and not (
                    {"ARTIFACT_UNVERIFIED", "RBD_OWNERSHIP_LEGACY"} & set(entry["protectedReasons"])):
                keep.add(row["checkpointRef"])
    latest = store.record(VERIFIED_PUBLICATION_KEY) or {}
    protected = set(store.request.get("protectedRefs", []))
    if latest:
        protected.add(latest["physicalContract"]["checkpointRef"])
    return rows, keep, protected


def retained_proof(store, row):
    from dr_checkpoint import CheckpointError
    try:
        proof = store.proof(row["checkpointRef"])
        if proof is not None:
            store.validate(proof)
            identity = proof_identity(proof)
            if all(row.get(k) == v for k, v in identity.items()):
                return proof
    except (CheckpointError, KeyError, TypeError, ValueError):
        pass
    return None


def classify_entry(store, proof, keep, protected, cutoff, floor):
    entry = store.inspect(proof)
    if entry["state"] == "DELETED":
        entry["eligible"] = False
        return entry
    ref = entry["checkpointRef"]
    if ref in keep:
        entry["protectedReasons"].append("RETENTION_COUNT")
    if ref in protected:
        entry["protectedReasons"].append("ACTIVE_REFERENCE")
    if cutoff and (not entry["createdEpoch"] or entry["createdEpoch"] >= cutoff):
        entry["protectedReasons"].append("RETENTION_AGE")
    if not floor:
        entry["protectedReasons"].append("RECOVERABLE_FLOOR_UNVERIFIED")
    entry["eligible"] = not entry["protectedReasons"]
    return entry


def execute_retention(request):
    from dr_checkpoint import CheckpointError, digest
    phase = request.get("phase")
    count, days = request.get("keepCount"), request.get("keepDays")
    limit, offset = request.get("limit", 30), request.get("offset", 0)
    selection = request.get("selection", [])
    if (phase not in {"preview", "prepare", "commit", "status"}
            or type(count) is not int or not 2 <= count <= 10000
            or type(days) is not int or not 0 <= days <= 36500
            or type(limit) is not int or not 1 <= limit <= 100
            or type(offset) is not int or offset < 0
            or not isinstance(selection, list) or len(selection) > MAX_CLEANUP_SETS):
        raise CheckpointError("DR_CHECKPOINT_POLICY_INVALID")
    refs = [item.get("checkpointRef") for item in selection]
    if len(set(refs)) != len(refs) or (phase == "preview" and refs):
        raise CheckpointError("DR_CHECKPOINT_SELECTION_INVALID")
    budget = request.get("budget", MAX_CLEANUP_SETS)
    if type(budget) is not int or not 1 <= budget <= MAX_CLEANUP_SETS or len(refs) > budget:
        raise CheckpointError("DR_CHECKPOINT_BUDGET_INVALID")
    if phase == "commit" and (not refs or not str(request.get("reason", "")).strip()):
        raise CheckpointError("DR_CHECKPOINT_SELECTION_INVALID")
    store = Store(request)
    result = {"state": "READY", "planUuid": request["planUuid"], "retentionProtocol": RETENTION_PROTOCOL,
              "sets": [], "physicalBytesMeaning": "ALLOCATED_NOT_EXCLUSIVE" if store.file else "UNAVAILABLE"}
    if phase == "status":
        for item in selection:
            ref = item["checkpointRef"]
            proof = store.record("ftctl-dr-set-" + digest(ref)[:32])
            if not proof or proof_identity(proof) != item:
                continue
            store.validate(proof)
            result["sets"].append(store.inspect(proof))
        return result

    cutoff = time.time() - days * 86400 if days else 0
    with RetentionIndex(store) as index:
        indexed = index.load()
        rebuilt = False
        if indexed is None:
            with storage_lock(store.contract, wait_seconds=3) as check:
                indexed = index.load()
                if indexed is None:
                    check()
                    indexed = index.rebuild(check)
                    rebuilt = True
        guard = storage_lock(store.contract, wait_seconds=3) if phase == "commit" else contextlib.nullcontext(lambda: None)
        with guard as check:
            if phase == "commit":
                # Another host may publish or delete while prepare is in flight. Admit only
                # a clean generation and re-read each affected manifest and journal under lock.
                indexed = index.load()
                if indexed is None:
                    raise CheckpointError("DR_CHECKPOINT_INDEX_REBUILD_REQUIRED")
            started = time.monotonic()
            header, data = indexed
            proofs, keep, protected = retention_inventory(store, count, data)
            floor = len(keep) >= count
            lookup = {row["checkpointRef"]: row for row in proofs}
            legacy_refs = {row["checkpointRef"] for row in proofs if row["legacy"]}
            excluded = keep | protected | legacy_refs
            possible = [row for row in reversed(proofs) if row["state"] != "DELETED"
                        and row["checkpointRef"] not in excluded and row["createdEpoch"] < (cutoff or float("inf"))]
            if phase == "preview":
                view = request.get("view", "active")
                rows = (possible if view == "candidates" else
                        [row for row in proofs if (row["state"] == "DELETED") == (view == "deleted")])
                for row in rows[offset:offset + limit]:
                    proof = retained_proof(store, row)
                    entry = classify_entry(store, proof, keep, protected, cutoff, floor) if proof else dict(
                        row, eligible=False, state="UNVERIFIED", protectedReasons=["ARTIFACT_UNVERIFIED"],
                        logicalBytes=None, allocatedBytes=None, disks=[])
                    result["sets"].append(entry)
                result["summary"] = {"total": len(rows), "recoverableFloor": len(keep),
                                     "candidateEstimate": len(possible), "invalidManifests": header["invalid"],
                                     "legacyOwnership": sum(lookup[ref]["state"] != "DELETED" for ref in legacy_refs),
                                     "deleted": sum(row["state"] == "DELETED" for row in proofs),
                                     "deleting": sum(row["state"] == "DELETING" for row in proofs),
                                     "oldestCandidateEpoch": possible[0]["createdEpoch"] if possible else None,
                                     "measuredAt": int(time.time() * 1000),
                                     "indexGeneration": header["generation"], "indexRebuilt": rebuilt}
                if store.file and store.root.exists():
                    stat = os.statvfs(store.root)
                    result["summary"].update(storageCapacityBytes=stat.f_blocks * stat.f_frsize,
                                             storageAvailableBytes=stat.f_bavail * stat.f_frsize)
                return result

            keys = ("checkpointRef", "producerRunUuid", "sequence", "manifestSha256")
            chosen = [(lookup.get(ref), item) for ref, item in zip(refs, selection)] if selection else [
                (row, {key: row[key] for key in keys}) for row in possible[offset:offset + 60]]
            if phase == "prepare":
                result["nextCandidateOffset"] = offset + 60 if offset + 60 < len(possible) else 0
            allocated = 0
            for row, item in chosen:
                proof = retained_proof(store, row) if row else None
                expected = proof_identity(proof) if proof else {}
                matches = (expected and all(expected.get(key) == item.get(key) for key in
                           ("checkpointRef", "manifestSha256"))) if phase == "prepare" else expected == item
                if not matches:
                    result["sets"].append(dict(item, state="UNVERIFIED", eligible=False))
                    continue
                entry = classify_entry(store, proof, keep, protected, cutoff, floor)
                if phase == "commit" and entry["state"] != "DELETED" and entry["eligible"]:
                    if time.monotonic() - started >= BATCH_SECONDS or (
                            allocated and allocated + (entry["allocatedBytes"] or 0) > FILE_BATCH_BYTES):
                        entry["deferred"] = True
                    else:
                        allocated += entry["allocatedBytes"] or 0
                        try:
                            entry = store.delete(proof, entry, check)
                            entry["eligible"] = False
                        except (RuntimeError, OSError, ValueError) as exc:
                            entry = store.inspect(proof)
                            entry.update(error=str(exc)[:500], eligible=False)
                if phase == "prepare" and not selection and not entry["eligible"]:
                    continue
                result["sets"].append(entry)
                if len(result["sets"]) >= budget:
                    break
            return result


def execute(request, *, detached=False):
    from dr_checkpoint import CheckpointError
    if not detached and request.get("retentionProtocol") == RETENTION_PROTOCOL:
        return execute_retention(request)
    selected = request.get("selected", [])
    attempt = request.get("automatic")
    if attempt is not None:
        if (detached or selected or not isinstance(attempt, dict)
                or type(attempt.get("sequence")) is not int or attempt["sequence"] <= 0
                or type(attempt.get("budget")) is not int or not 1 <= attempt["budget"] <= 10):
            raise CheckpointError("DR_CHECKPOINT_AUTO_REQUEST_INVALID")
        request = dict(request, reason="Automatic checkpoint cleanup " + str(attempt["sequence"]))
    store = Store(request)
    guard = storage_lock(store.contract) if selected or attempt is not None else contextlib.nullcontext(lambda: None)
    with guard as check:
        pairs = store.preview(detached=detached)
        receipt = automatic_cleanup(store, pairs, attempt, check) if attempt is not None else None
        if selected:
            if not str(request.get("reason", "")).strip():
                raise CheckpointError("DR_CHECKPOINT_REASON_REQUIRED")
            by_ref = {e["checkpointRef"]: (p,e) for p,e in pairs}
            chosen = []
            for item in selected:
                if item["checkpointRef"] not in by_ref:
                    raise CheckpointError("DR_CHECKPOINT_SELECTION_STALE")
                proof, entry = by_ref[item["checkpointRef"]]
                if item["manifestSha256"] != proof["manifestSha256"] or entry["protectedReasons"]:
                    raise CheckpointError("DR_CHECKPOINT_SELECTION_PROTECTED_OR_STALE")
                chosen.append((proof,entry))
            for proof,entry in chosen:
                entry.update(store.delete(proof, entry, check))
                entry["eligible"] = False
        result = {"state": "READY", "planUuid": request["planUuid"], "sets": [entry for _, entry in pairs],
                  "physicalBytesMeaning": "ALLOCATED_NOT_EXCLUSIVE" if store.file else "UNAVAILABLE",
                  "automaticCleanup": receipt is not None}
        if receipt is not None:
            result["automaticReceipt"] = receipt
        return result
