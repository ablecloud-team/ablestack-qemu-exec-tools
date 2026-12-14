# SPDX-License-Identifier: Apache-2.0
import json
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib" / "ftctl"))

from xcolo_capabilities import Domain, Failure, Pair, REQUIRES_RETURN_PATH


class Peer(Domain):
    """Model QMP wire replies, including errors returned with a successful virsh exit."""

    def __init__(self, role, modern):
        super().__init__(role, "fake", role + "-vm", 1)
        self.instance = "1" if role == "primary" else "2"
        self.modern = modern
        self.number = (11, 1, 4) if modern else (10, 1, 5)
        self.values = {"x-colo": False, "return-path": False}
        self.writes = []
        self.reads = 0
        self.busy = False
        self.reject = None
        self.replies = []

    def virsh(self, *args):
        if args[0] == "domid":
            return self.instance
        assert args[1] == self.instance
        request = json.loads(args[2])
        command = request["execute"]
        if command == "query-version":
            reply = {"qemu": dict(zip(("major", "minor", "micro"), self.number))}
        elif command == "query-migrate":
            reply = {"status": "colo"} if self.busy else {}
        elif command == "query-migrate-capabilities":
            self.reads += 1
            if self.replies:
                override = self.replies.pop(0)
                if isinstance(override, Failure):
                    raise override
                if override is not None:
                    return override
            reply = [{"capability": k, "state": v} for k, v in self.values.items()]
        else:
            assert command == "migrate-set-capabilities"
            caps = request["arguments"]["capabilities"]
            assert len(caps) == 2 and all(isinstance(row["state"], bool) for row in caps)
            proposal = {row["capability"]: row["state"] for row in caps}
            path = proposal["return-path"]
            self.writes.append((proposal["x-colo"], path))
            if self.reject and (path or not self.modern):
                return self.reject
            if self.modern and proposal["x-colo"] and not path:
                return json.dumps({"error": {"class": "GenericError", "desc": REQUIRES_RETURN_PATH}})
            self.values.update(proposal)
            reply = {}
        return json.dumps({"return": reply})


def peers(primary=True, secondary=True):
    return Pair(Peer("primary", primary), Peer("secondary", secondary))


class Negotiation(unittest.TestCase):
    def test_required_on_both(self):
        pair = peers()
        receipt = pair.negotiate()
        self.assertEqual(pair.expected, "yes")
        for p in pair.peers:
            self.assertEqual(p.writes, [(True, False), (True, True)])
            self.assertEqual(p.reads, 2)
        pair.recheck(receipt)
        self.assertTrue(all(p.reads == 3 for p in pair.peers))

    def test_old_builds_stay_off(self):
        for version in ((9, 2, 4), (10, 1, 5)):
            pair = peers(False, False)
            for p in pair.peers:
                p.number = version
            pair.recheck(pair.negotiate())
            for p in pair.peers:
                self.assertEqual(p.writes, [(True, False)])
                self.assertEqual(p.observed, ("yes", "no"))

    def test_dependency_not_inferred_from_version(self):
        pair = peers()
        for p in pair.peers:
            p.number = (10, 1, 5)
        pair.negotiate()
        self.assertEqual(pair.expected, "yes")

    def test_mixed_builds_both_directions(self):
        for first in (True, False):
            pair = peers(first, not first)
            with self.assertRaisesRegex(Failure, "incompatible_peers") as failure:
                pair.negotiate()
            self.assertEqual(failure.exception.role, "primary" if first else "secondary")
            self.assertEqual(pair.rollback, "restored")
            for p in pair.peers:
                self.assertFalse(any(p.values.values()))
                self.assertFalse(any(path for _, path in p.writes))

    def test_other_errors_cannot_enable_return_path(self):
        for error in ["", "[]", "{}", "bad json", '{"return":null}',
                      '{"error":{"class":"GenericError","desc":"replication unavailable"}}',
                      '{"error":{"desc":"Capability switchover-ack requires return-path"}}',
                      json.dumps({"error": {"class": "Other", "desc": REQUIRES_RETURN_PATH}})]:
            pair = peers(False, False)
            pair.secondary.reject = error or " "
            with self.assertRaises(Failure):
                pair.negotiate()
            self.assertEqual(pair.secondary.writes, [(True, False)])
            self.assertFalse(pair.primary.writes)

    def test_rejected_retry_restores_previous_state(self):
        pair = peers()
        pair.secondary.values["return-path"] = True
        pair.primary.reject = '{"error":{"desc":"denied"}}'
        with self.assertRaisesRegex(Failure, "qmp_rejected"):
            pair.negotiate()
        self.assertEqual(pair.rollback, "restored")
        self.assertEqual(pair.secondary.writes[-1], (False, True))
        pair.primary.reject = None
        pair.recheck(pair.negotiate())

    def test_busy_peer_prevents_either_write(self):
        pair = peers()
        pair.primary.busy = True
        with self.assertRaisesRegex(Failure, "migration_busy"):
            pair.negotiate()
        self.assertFalse(any(p.writes for p in pair.peers))

    @patch("xcolo_capabilities.time.sleep")
    def test_transient_query_retried_without_reapplying(self, sleep):
        pair = peers()
        pair.primary.replies = [None, Failure("primary", "transport")]
        pair.negotiate()
        self.assertEqual(pair.primary.reads, 3)
        self.assertEqual(len(pair.primary.writes), 2)
        sleep.assert_called_once()

    @patch("xcolo_capabilities.time.sleep")
    def test_unavailable_not_equivalent_to_omitted(self, sleep):
        pair = peers(False, False)
        pair.primary.replies = [None] + [Failure("primary", "transport")] * 3
        with self.assertRaisesRegex(Failure, "transport"):
            pair.negotiate()
        self.assertEqual(pair.rollback, "restored")
        self.assertEqual(sleep.call_count, 2)

    def test_omission_needs_legacy_snapshot_and_successful_off_set(self):
        pair = peers(False, False)
        omitted = '{"return":[{"capability":"x-colo","state":true}]}'
        pair.secondary.replies = [omitted, omitted, omitted]
        pair.recheck(pair.negotiate())
        self.assertEqual(pair.secondary.observed, ("yes", "omitted"))
        for modern in (True, False):
            pair = peers(modern, modern)
            pair.primary.replies = [None, omitted]
            with self.assertRaisesRegex(Failure, "return_path_mismatch"):
                pair.negotiate()

    def test_mismatched_or_malformed_readback_is_fatal(self):
        colo = {"capability": "x-colo", "state": True}
        path = {"capability": "return-path", "state": True}
        for values in ([colo, path, path], [colo, dict(path, state=1)], [path],
                       [dict(colo, state=False), path], [colo, dict(path, state=False)], {}):
            pair = peers()
            pair.primary.replies = [None, json.dumps({"return": values})]
            with self.assertRaises(Failure):
                pair.negotiate()
            self.assertEqual(pair.rollback, "restored")

    def test_legacy_unexpected_on_is_fatal(self):
        pair = peers(False, False)
        pair.secondary.replies = [None, '{"return":[{"capability":"x-colo","state":true},'
                                       '{"capability":"return-path","state":true}]}']
        with self.assertRaisesRegex(Failure, "return_path_mismatch"):
            pair.negotiate()

    def test_recheck_detects_process_replacement_and_drift(self):
        pair = peers()
        receipt = pair.negotiate()
        pair.primary.values["x-colo"] = False
        with self.assertRaisesRegex(Failure, "x_colo_disabled"):
            pair.recheck(receipt)
        pair.primary.instance = "3"
        with self.assertRaisesRegex(Failure, "domain_changed"):
            pair.recheck(receipt)
        with self.assertRaisesRegex(Failure, "missing_negotiation"):
            pair.recheck("")

    def test_rollback_preserves_first_failure(self):
        pair = peers()
        pair.primary.reject = '{"error":{"desc":"rejected"}}'
        with patch.object(pair.secondary, "restore", side_effect=Failure("secondary", "domain_changed")):
            with self.assertRaisesRegex(Failure, "qmp_rejected") as failure:
                pair.negotiate()
        self.assertEqual(failure.exception.role, "primary")
        self.assertEqual(pair.rollback, "unconfirmed_secondary")
        self.assertEqual(len(pair.secondary.writes), 2)


if __name__ == "__main__":
    unittest.main()
