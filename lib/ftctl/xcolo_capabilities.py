# SPDX-License-Identifier: Apache-2.0
"""Negotiate the migration channel for one FT protection attempt."""

import argparse
import json
import subprocess
import time

REQUIRES_RETURN_PATH = "Capability 'x-colo' requires capability 'return-path'"
# Only allow an omitted field on the historical off path, never on a failed query.
LEGACY = {"9.2.4", "10.1.5"}
IDLE = ("none", "completed", "cancelled", "failed")


class Failure(Exception):
    def __init__(self, role, reason, required="none"):
        super().__init__(reason)
        self.role, self.reason, self.required = role, reason, required


class Domain:
    """Address a running instance by libvirt ID so a replacement cannot inherit a write."""

    def __init__(self, role, uri, name, timeout):
        self.role, self.uri, self.name, self.timeout = role, uri, name, timeout
        self.id = None
        self.observed = ("unknown", "unknown")
        self.omitted = False

    def virsh(self, *args):
        try:
            return subprocess.run(
                ["virsh", "-c", self.uri, *args], check=True, timeout=self.timeout,
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
            ).stdout.strip()
        except (OSError, subprocess.SubprocessError, UnicodeError) as error:
            raise Failure(self.role, "transport") from error

    def bind(self, expected=None):
        current = self.virsh("domid", self.name)
        if not current.isdecimal() or (expected is not None and current != expected):
            raise Failure(self.role, "domain_changed")
        self.id = current

    def qmp(self, command, **arguments):
        request = json.dumps({"execute": command, "arguments": arguments})
        raw = self.virsh("qemu-monitor-command", self.id, request)
        try:
            reply = json.loads(raw)
        except ValueError as error:
            raise Failure(self.role, "invalid_reply") from error
        if not isinstance(reply, dict) or ("error" in reply) == ("return" in reply):
            raise Failure(self.role, "invalid_reply")
        if "error" in reply:
            error = reply["error"]
            if (command == "migrate-set-capabilities" and isinstance(error, dict)
                    and error.get("class") == "GenericError" and error.get("desc") == REQUIRES_RETURN_PATH):
                raise Failure(self.role, "requires_return_path", "return-path")
            raise Failure(self.role, "qmp_rejected")
        return reply["return"]

    def idle(self):
        status = self.qmp("query-migrate")
        if not isinstance(status, dict) or status.get("status", "none") not in IDLE:
            raise Failure(self.role, "migration_busy")

    def read(self):
        self.observed = ("unknown", "unknown")
        for attempt in range(3):
            try:
                reply = self.qmp("query-migrate-capabilities")
                break
            except Failure as error:
                if error.reason != "transport" or attempt == 2:
                    raise
                time.sleep(1)
        if not isinstance(reply, list):
            raise Failure(self.role, "invalid_capabilities")
        values = {}
        for item in reply:
            if (not isinstance(item, dict) or not isinstance(item.get("capability"), str)
                    or not isinstance(item.get("state"), bool) or item["capability"] in values):
                raise Failure(self.role, "invalid_capabilities")
            values[item["capability"]] = "yes" if item["state"] else "no"
        self.observed = values.get("x-colo", "unknown"), values.get("return-path", "omitted")
        if "x-colo" not in values:
            raise Failure(self.role, "missing_x_colo", "x-colo")
        return self.observed

    def snapshot(self):
        self.bind()
        self.idle()
        version = self.qmp("query-version")
        numbers = version.get("qemu") if isinstance(version, dict) else None
        if not isinstance(numbers, dict) or any(type(numbers.get(k)) is not int for k in ("major", "minor", "micro")):
            raise Failure(self.role, "invalid_version")
        self.version = "{major}.{minor}.{micro}".format(**numbers)
        self.original = self.read()
        if self.original[1] == "omitted":
            if self.version not in LEGACY:
                raise Failure(self.role, "missing_return_path", "return-path")
            self.omitted = True

    def set_caps(self, colo, path):
        result = self.qmp("migrate-set-capabilities", capabilities=[
            {"capability": "return-path", "state": path == "yes"},
            {"capability": "x-colo", "state": colo == "yes"},
        ])
        if result != {}:
            raise Failure(self.role, "invalid_reply")

    def verify(self, expected):
        self.bind(self.id)
        colo, path = self.read()
        if colo != "yes":
            raise Failure(self.role, "x_colo_disabled", "x-colo")
        if path != expected and not (path == "omitted" and self.omitted and expected == "no"):
            raise Failure(self.role, "return_path_mismatch", "return-path")

    def restore(self):
        self.bind(self.id)
        self.idle()
        observed = self.observed
        try:
            if self.read() != self.original:
                self.set_caps(*self.original)
                if self.read() != self.original:
                    raise Failure(self.role, "restore_mismatch")
        finally:
            self.observed = observed


class Pair:
    def __init__(self, primary, secondary):
        self.primary, self.secondary = primary, secondary
        self.peers = (secondary, primary)
        self.expected = "unknown"
        self.rollback = "none"

    def negotiate(self):
        for peer in self.peers:
            peer.snapshot()
        changed = []
        required = []
        self.expected = "no"
        try:
            for peer in self.peers:
                # An interrupted set may have taken effect. Inspect it during rollback.
                changed.append(peer)
                try:
                    peer.set_caps("yes", "no")
                except Failure as error:
                    if error.reason != "requires_return_path":
                        raise
                    changed.pop()
                    required.append(peer)
            if len(required) == 1:
                raise Failure(required[0].role, "incompatible_peers", "return-path")
            if required:
                self.expected = "yes"
                for peer in self.peers:
                    changed.append(peer)
                    peer.set_caps("yes", "yes")
            for peer in self.peers:
                peer.verify(self.expected)
        except Failure:
            failed = []
            for peer in reversed(changed):
                try:
                    peer.restore()
                except Failure:
                    failed.append(peer.role)
            if changed:
                self.rollback = "unconfirmed_" + "_".join(failed) if failed else "restored"
            raise
        # Only the calling shell frame holds this receipt. Never reuse it across attempts.
        return ":".join([self.expected] + [
            peer.id + ("o" if peer.omitted else "") for peer in self.peers
        ])

    def recheck(self, receipt):
        parts = receipt.split(":")
        if len(parts) != 3 or parts[0] not in ("yes", "no"):
            raise Failure("pair", "missing_negotiation")
        self.expected = parts[0]
        for peer, token in zip(self.peers, parts[1:]):
            peer.omitted = token.endswith("o")
            peer.id = token[:-1] if peer.omitted else token
            peer.verify(self.expected)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("primary_uri")
    parser.add_argument("primary")
    parser.add_argument("secondary_uri")
    parser.add_argument("secondary")
    parser.add_argument("timeout", type=int)
    parser.add_argument("--verify")
    args = parser.parse_args()
    pair = Pair(Domain("primary", args.primary_uri, args.primary, args.timeout),
                Domain("secondary", args.secondary_uri, args.secondary, args.timeout))
    receipt = "-"
    try:
        if args.verify is None:
            receipt = pair.negotiate()
        else:
            pair.recheck(args.verify)
            receipt = args.verify
        role, reason, required = "pair", "verified", "none"
    except Failure as error:
        role, reason, required = error.role, error.reason, error.required
    # The shell log formatter expects space-free tokens and must never see URIs or raw errors.
    print(role, reason, required, pair.expected, *pair.primary.observed, *pair.secondary.observed,
          pair.rollback, receipt)
    return int(reason != "verified")


if __name__ == "__main__":
    raise SystemExit(main())
