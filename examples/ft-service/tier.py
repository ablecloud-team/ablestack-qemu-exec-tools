"""Isolated validation workload, run one process per guest. No automatic retries."""
import http.client
import http.server
import json
import re
import sqlite3
import sys
from contextlib import closing

PORT = {"web": 18081, "app": 18082, "db": 18083}


class Conflict(Exception):
    pass


def database(method, path, body):
    with closing(sqlite3.connect("records.db", timeout=3)) as db:
        db.execute("PRAGMA synchronous=FULL")
        with db:
            if path == "/audit":
                return json.dumps(db.execute("SELECT id,payload FROM records ORDER BY id").fetchall()).encode()
            if method == "POST":
                db.execute("INSERT INTO records VALUES (?,?) ON CONFLICT(id) DO NOTHING",
                           (path[1:], body.decode()))
            row = db.execute("SELECT payload FROM records WHERE id=?", (path[1:],)).fetchone()
            if row is None:
                raise LookupError("missing record")
            if method == "POST" and row[0] != body.decode():
                raise Conflict()
            return row[0].encode()


def forward(method, path, body):
    port, timeout = (18082, 5) if role == "web" else (18083, 4)
    with closing(http.client.HTTPConnection(target, port, timeout=timeout)) as conn:
        conn.request(method, path, body=body)
        response = conn.getresponse()
        result = response.read()
        if response.status == 409:
            raise Conflict()
        if response.status != 200:
            raise ValueError(response.status)
        return result


class Service(http.server.BaseHTTPRequestHandler):
    timeout = 120

    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.client_address[0] != source:
            return self.send_error(403)
        if not (self.path == "/audit" and self.command == "GET" or
                re.fullmatch("/[0-9a-f]{16}", self.path)):
            return self.send_error(400)
        size = self.headers.get("Content-Length", "0")
        expected = 32 if self.command == "POST" else 0
        if (self.headers.get("Transfer-Encoding") or len(self.headers.get_all("Content-Length", [])) > 1
                or size != str(expected)):
            return self.send_error(400)
        body = self.rfile.read(expected)
        if expected and not re.fullmatch(b"[0-9a-f]{32}", body):
            return self.send_error(400)
        try:
            call = database if role == "db" else forward
            result = call(self.command, self.path, body)
            if role == "app" and expected and not body == result == forward("GET", self.path, b""):
                raise ValueError("readback mismatch")
        except Conflict:
            return self.send_error(409)
        except (OSError, ValueError, LookupError, sqlite3.Error, http.client.HTTPException):
            return self.send_error(503)
        self.send_response(200)
        self.send_header("Content-Length", str(len(result)))
        self.end_headers()
        self.wfile.write(result)

    do_POST = do_GET


if __name__ == "__main__":
    role, source, target = sys.argv[1:]
    if role == "db":
        with closing(sqlite3.connect("records.db")) as conn:
            conn.execute("CREATE TABLE IF NOT EXISTS records (id TEXT PRIMARY KEY, payload TEXT NOT NULL)")
    http.server.ThreadingHTTPServer(("0.0.0.0", PORT[role]), Service).serve_forever()
