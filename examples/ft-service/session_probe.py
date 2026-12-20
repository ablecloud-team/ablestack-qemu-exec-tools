"""Lab probe. No credentials or production data. Restrict to one observer IP."""
import concurrent.futures
import http.client
import http.server
import secrets
import socket
import socketserver
import sqlite3
import sys
import threading
import time

PORT = 18190


def serve(bind, observer):
    from websockets.sync.server import serve as serve_ws

    class Access:
        def verify_request(self, request, address):
            return address[0] == observer

    class HTTP(Access, http.server.ThreadingHTTPServer):
        pass

    class TCP(Access, socketserver.ThreadingTCPServer):
        allow_reuse_address = True
        daemon_threads = True

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        timeout = 90

        def log_message(self, *args):
            pass

        def do_GET(self):
            if self.path == "/login":
                self.identity = secrets.token_hex(12)
                self.cookie = "sid=" + secrets.token_hex(16)
                self.sequence = 0
                self.send_response(200)
                self.send_header("Set-Cookie", self.cookie + "; HttpOnly; SameSite=Strict")
            elif (getattr(self, "cookie", None) and self.headers.get("Cookie") == self.cookie
                  and self.path == "/" + str(self.sequence + 1)):
                self.sequence += 1
                self.send_response(200)
            else:
                return self.send_error(403)
            data = f"{self.identity} {self.sequence}".encode()
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    class Lines(socketserver.StreamRequestHandler):
        timeout = 90

        def handle(self):
            sid = secrets.token_hex(12)
            db = sqlite3.connect(":memory:")
            try:
                if self.server.server_address[1] == PORT + 3:
                    db.execute("CREATE TEMP TABLE session AS SELECT ? AS sid, 0 AS n", (sid,))
                for n in range(10000):
                    if self.rfile.readline(64) != f"{n}\n".encode():
                        break
                    if self.server.server_address[1] == PORT + 3:
                        sid, expected = db.execute("SELECT sid,n FROM session").fetchone()
                        if expected != n:
                            break
                        db.execute("UPDATE session SET n=n+1")
                        db.commit()
                    self.wfile.write(f"{sid} {n}\n".encode())
            finally:
                db.close()

    def websocket(ws):
        if ws.remote_address[0] != observer:
            return
        sid = secrets.token_hex(12)
        for n, message in enumerate(ws):
            if message != str(n):
                return
            ws.send(f"{sid} {n}")

    for server in (HTTP((bind, PORT), Handler), TCP((bind, PORT + 2), Lines),
                   TCP((bind, PORT + 3), Lines)):
        threading.Thread(target=server.serve_forever, daemon=True).start()
    with serve_ws(websocket, bind, PORT + 1, max_size=128) as server:
        server.serve_forever()


def probe(host, kind, duration):
    import websocket
    start = time.monotonic()
    if kind == 0:
        link = http.client.HTTPConnection(host, PORT, timeout=15)
        link.connect()
        sock = link.sock
    elif kind == 1:
        link = websocket.create_connection(f"ws://{host}:{PORT+1}/", timeout=15,
                                           http_no_proxy=[host])
        sock = link.sock
    else:
        sock = link = socket.create_connection((host, PORT + kind), timeout=15)
        reader = sock.makefile("rb")
    local = sock.getsockname()[1]
    n = 0
    try:
        while time.monotonic() - start < duration:
            t = time.monotonic()
            if kind == 0:
                if link.sock is not sock:
                    raise RuntimeError("socket replaced")
                link.request("GET", f"/{n}" if n else "/login",
                             headers={"Cookie": cookie} if n else {})
                r = link.getresponse()
                if not n:
                    cookie = r.getheader("Set-Cookie").split(";")[0]
                reply = r.read().decode()
            elif kind == 1:
                link.send(str(n))
                reply = link.recv()
            else:
                sock.sendall(f"{n}\n".encode())
                reply = reader.readline(96).decode().strip()
            if not n:
                sid = reply.split()[0]
            if reply != f"{sid} {n}" or sock.getsockname()[1] != local:
                raise RuntimeError("session discontinuity")
            print(time.time(), kind, local, sid, n, round((time.monotonic()-t)*1000, 2), flush=True)
            n += 1
            time.sleep(max(0, 1 - (time.monotonic() - t)))
    finally:
        link.close()


if __name__ == "__main__":
    mode, host, arg = sys.argv[1:]
    if mode == "serve":
        serve(host, arg)
    elif mode == "probe":
        with concurrent.futures.ThreadPoolExecutor(4) as pool:
            futures = [pool.submit(probe, host, i, int(arg)) for i in range(4)]
            for f in futures:
                f.result()
