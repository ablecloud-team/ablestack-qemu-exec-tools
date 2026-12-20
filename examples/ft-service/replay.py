"""Synthetic ambiguity tests. Run only against a dedicated, idle tier.py chain."""
import concurrent.futures
import http.client
import json
import secrets
import sys
import time
from contextlib import closing


def check(ok, message):
    if not ok:
        raise RuntimeError(message)


def send(key, body=None, drop=False):
    with closing(http.client.HTTPConnection(sys.argv[1], 18081, timeout=10)) as conn:
        conn.request("POST" if body else "GET", "/" + key, body=body)
        if drop:
            # Leave the response unread and close the client socket.
            return
        resp = conn.getresponse()
        return resp.status, resp.read()


def audit():
    code, raw = send("audit")
    check(code == 200, "audit unavailable")
    pairs = json.loads(raw)
    check(len(pairs) == len(dict(pairs)), "duplicate key")
    return dict(pairs)


def exercise():
    before = audit()
    lost, unsent, race = (secrets.token_hex(8) for _ in range(3))
    data = {key: secrets.token_hex(16) for key in (lost, unsent, race)}
    check(before.keys().isdisjoint(data), "id collision")
    send(lost, data[lost], drop=True)
    for _ in range(10):
        seen = audit()
        if lost in seen:
            break
        time.sleep(.5)
    check(seen.get(lost) == data[lost] and unsent not in seen, "ambiguous write")
    print("unread response: stored; unsent: absent")
    for key in (lost, unsent):
        check(send(key, data[key]) == (200, data[key].encode()), "explicit replay")
    conflict = ("0" if data[lost][0] != "0" else "1") + data[lost][1:]
    check(send(lost, conflict)[0] == 409, "conflict not rejected")
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        replies = list(pool.map(lambda _: send(race, data[race]), range(4)))
    check(replies == [(200, data[race].encode())] * 4, "concurrent duplicates")
    check(audit() == {**before, **data}, "unexpected data")
    print("existing", len(before), "new 3; conflict 409; same-key parallel 4/4; audit OK")


if __name__ == "__main__":
    exercise()
