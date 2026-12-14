#!/usr/bin/env python3
# Licensed under the Apache License, Version 2.0 (the "License").
"""Run the V2K and N2K signed transport against local HTTP and HTTPS endpoints."""

import contextlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import ssl
import subprocess
import tempfile
import threading
import unittest
from urllib.parse import parse_qs, urlsplit

ROOT = Path(__file__).resolve().parents[1]


class ApiHandler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def handle_request(self):
        if self.path.startswith("/redirect"):
            self.send_response(302)
            self.send_header("Location", "http://127.0.0.1:1/client/api")
            self.end_headers()
            return
        query = urlsplit(self.path).query if self.command == "GET" else (
            self.rfile.read(int(self.headers["Content-Length"])).decode()
        )
        if not {"command", "apikey", "signature"}.issubset(k.lower() for k in parse_qs(query)):
            self.send_error(400)
            return
        self.send_response(200)
        self.end_headers()
        self.wfile.write(self.command.encode())

    do_GET = do_POST = handle_request


@contextlib.contextmanager
def server(certificate=None, private_key=None):
    with ThreadingHTTPServer(("127.0.0.1", 0), ApiHandler) as endpoint:
        scheme = "http"
        if certificate:
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(certificate, private_key)
            endpoint.socket = context.wrap_socket(endpoint.socket, server_side=True)
            scheme = "https"
        thread = threading.Thread(target=endpoint.serve_forever, daemon=True)
        thread.start()
        try:
            yield f"{scheme}://127.0.0.1:{endpoint.server_port}"
        finally:
            endpoint.shutdown()
            thread.join()


def issue_certificate(directory, name, san):
    ca, ca_key, csr, key, cert, extensions = [
        directory / f"{name}-{suffix}" for suffix in ("ca.crt", "ca.key", "req", "key", "crt", "ext")
    ]
    extensions.write_text(f"subjectAltName={san}\n")
    for args in (
        ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-subj", f"/CN={name} CA",
         "-days", "1", "-out", ca, "-keyout", ca_key],
        ["req", "-newkey", "rsa:2048", "-nodes", "-subj", f"/CN={name}", "-out", csr, "-keyout", key],
        ["x509", "-req", "-in", csr, "-CA", ca, "-CAkey", ca_key, "-set_serial", "2",
         "-days", "1", "-extfile", extensions, "-out", cert],
    ):
        subprocess.run(["openssl", *args], check=True, capture_output=True)
    return ca, cert, key


class MoldApiTlsTest(unittest.TestCase):
    def call(self, tool, endpoint, command, ca=None):
        env = os.environ.copy()
        for key in ("ABLESTACK_MOLD_CA_FILE", "V2K_CLOUD_CA_FILE", "N2K_CLOUD_CA_FILE"):
            env.pop(key, None)
        env.update(CURL_CA_BUNDLE="/nonexistent-source-ca", SSL_CERT_FILE="/nonexistent-source-ca",
                   NO_PROXY="127.0.0.1", no_proxy="127.0.0.1")
        if ca:
            env[f"{tool.upper()}_CLOUD_CA_FILE"] = str(ca)
        return subprocess.run(
            ["bash", "-c", f'source "$1"; {tool}_cloud_api_get "$2" api-key-test test-secret "$3"',
             "_", str(ROOT / "lib" / tool / "cloudstack_api.sh"), endpoint, command],
            env=env, capture_output=True, text=True, timeout=10,
        )

    def test_v2k_failure_is_scoped_to_the_latest_attempt_for_the_workdir(self):
        worker = """
          source lib/v2k/fleet.sh
          fixture_dir="$1"
          v2k_fleet_root_dir() { printf '%s\\n' "$fixture_dir"; }
          mkdir -p "$fixture_dir/001/state" "$fixture_dir/002/state" "$fixture_dir/003/state"
          v2k_fleet_update_state_simple "$fixture_dir/001/state/vm.json" vm phase1 failed /work/one 90
          v2k_fleet_update_state_simple "$fixture_dir/002/state/vm.json" vm phase1 failed /work/two 91
          v2k_fleet_read_task_state vm /work/one
          v2k_fleet_update_state_simple "$fixture_dir/003/state/vm.json" vm phase1 running /work/one
          v2k_fleet_read_task_state vm /work/one
          v2k_fleet_read_task_state vm /work/two
        """
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run(["bash", "-c", worker, "_", tmp], cwd=ROOT,
                                    check=True, capture_output=True, text=True, timeout=10)
        first, retried, separate = [json.loads(line) for line in result.stdout.splitlines()]
        self.assertEqual(first["error_code"], "MOLD_TLS_CERTIFICATE_VERIFY_FAILED")
        self.assertEqual(retried["state"], "running")
        self.assertEqual(separate["error_code"], "MOLD_TLS_CA_INVALID")

    def test_signed_http_and_https(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.ExitStack() as stack:
            path = Path(tmp)
            ca, cert, key = issue_certificate(path, "valid", "IP:127.0.0.1")
            wrong_ca, wrong_cert, wrong_key = issue_certificate(path, "wrong", "DNS:wrong.example")
            http = stack.enter_context(server())
            https = stack.enter_context(server(cert, key))
            wrong = stack.enter_context(server(wrong_cert, wrong_key))
            for tool in ("v2k", "n2k"):
                for endpoint, root in ((http, path / "missing"), (https, ca)):
                    for command, method in (("listHosts", "GET"), ("importVolume", "POST")):
                        with self.subTest(tool=tool, endpoint=endpoint, method=method):
                            result = self.call(tool, endpoint + "/client/api", command, root)
                            self.assertEqual((result.returncode, result.stdout), (0, method), result.stderr)
                for endpoint, root in ((https, None), (https, wrong_ca), (wrong, wrong_ca)):
                    result = self.call(tool, endpoint + "/client/api", "listHosts", root)
                    self.assertEqual(result.returncode, 90, result.stderr)
                    self.assertIn("MOLD_TLS_CERTIFICATE_VERIFY_FAILED", result.stderr)
                    self.assertNotIn("api-key-test", result.stderr)
                bad_file = self.call(tool, https + "/client/api", "listHosts", path / "missing")
                self.assertEqual(bad_file.returncode, 91)
                redirect = self.call(tool, https + "/redirect", "listHosts", ca)
                self.assertNotEqual(redirect.returncode, 0)
                self.assertIn("returned a redirect", redirect.stderr)


if __name__ == "__main__":
    unittest.main()
