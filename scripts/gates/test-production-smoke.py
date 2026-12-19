import json
import os
from pathlib import Path
import ssl
import subprocess
import tempfile
import threading
import unittest
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, HTTPServer


TENANT = "00000000-0000-0000-0000-000000000001"
JOB = "00000000-0000-0000-0000-000000000002"
STAFF = "00000000-0000-0000-0000-000000000003"
OTHER = "00000000-0000-0000-0000-000000000004"
TOKEN = "synthetic-smoke-token"
JOB_PATH = f"/api/v1/jobs/{JOB}?tenant_id={TENANT}"
GATE = Path(__file__).with_name("verify-gate.sh").resolve()


@dataclass
class Fixture:
    ready: dict = field(default_factory=lambda: {
        "ready": True, "execution_mode": "production", "db_connected": True,
        "schemas_verified": True, "demo_fallback_active": False,
    })
    truncated_401: bool = False
    job_status: int = 200
    job_tenant: str = TENANT
    job_id: str = JOB
    allocation_tenant: str = TENANT
    result_tenant: str = TENANT
    assigned_job: str = JOB
    assigned_staff: str = STAFF
    requests: list = field(default_factory=list)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def reply(self, code, body):
        payload = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self):
        fixture = self.server.fixture
        if self.path == "/api/v1/readyz":
            self.reply(200, fixture.ready)
            return
        if self.path != JOB_PATH:
            self.reply(404, {})
            return
        if self.headers.get("Authorization") != f"Bearer {TOKEN}":
            if fixture.truncated_401:
                self.send_response(401)
                self.send_header("Content-Length", "1")
                self.end_headers()
            else:
                self.reply(401, {})
            return
        self.reply(fixture.job_status, {"job": {"tenant_id": fixture.job_tenant, "job_id": fixture.job_id}})

    def do_POST(self):
        if (self.path != "/api/v1/matching/global-mcmf"
                or self.headers.get("Authorization") != f"Bearer {TOKEN}"):
            self.reply(401, {})
            return
        fixture = self.server.fixture
        fixture.requests.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
        self.reply(200, {
            "tenant_id": fixture.allocation_tenant,
            "result": {
                "tenant_id": fixture.result_tenant,
                "optimality_scope": "all_eligible_candidates",
                "assignments": [{"job_id": fixture.assigned_job, "staff_id": fixture.assigned_staff}],
            },
        })


class ProductionSmoke(unittest.TestCase):
    def test_fixture_identity(self):
        with tempfile.TemporaryDirectory() as directory:
            cert, key = (Path(directory) / name for name in ("cert.pem", "key.pem"))
            subprocess.run([
                "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1",
                "-keyout", str(key), "-out", str(cert),
            ], check=True, capture_output=True)
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(cert, key)
            with HTTPServer(("127.0.0.1", 0), Handler) as server:
                server.socket = context.wrap_socket(server.socket, server_side=True)
                thread = threading.Thread(target=server.serve_forever)
                thread.start()
                try:
                    env = dict(
                        os.environ, SERVICE_API_BFF_URI=f"https://127.0.0.1:{server.server_port}",
                        CURL_CA_BUNDLE=str(cert), NO_PROXY="127.0.0.1", no_proxy="127.0.0.1",
                        BFF_SMOKE_TOKEN=TOKEN, BFF_SMOKE_TENANT_ID=TENANT, BFF_SMOKE_JOB_ID=JOB,
                    )
                    missing_fallback = Fixture()
                    del missing_fallback.ready["demo_fallback_active"]
                    for case, fixture, expected_error, reaches_allocation in [
                        ("known job", Fixture(), None, True),
                        ("missing readiness flag", missing_fallback, "Production readiness", False),
                        ("incomplete 401", Fixture(truncated_401=True), "Unauthenticated fixture", False),
                        ("redirect", Fixture(job_status=302), "Authenticated job response", False),
                        ("wrong read tenant", Fixture(job_tenant=OTHER), "Authenticated job response", False),
                        ("wrong job returned", Fixture(job_id=OTHER), "Authenticated job response", False),
                        ("wrong outer tenant", Fixture(allocation_tenant=OTHER), "Allocation did not assign", True),
                        ("wrong inner tenant", Fixture(result_tenant=OTHER), "Allocation did not assign", True),
                        ("wrong job assigned", Fixture(assigned_job=OTHER), "Allocation did not assign", True),
                        ("invalid staff ID", Fixture(assigned_staff=""), "Allocation did not assign", True),
                    ]:
                        with self.subTest(case=case):
                            server.fixture = fixture
                            result = subprocess.run(["bash", str(GATE), "production-smoke"],
                                                    env=env, capture_output=True, text=True, timeout=10)
                            self.assertEqual(result.returncode == 0, expected_error is None,
                                             result.stdout + result.stderr)
                            if expected_error:
                                self.assertIn(expected_error, result.stderr)
                            self.assertEqual(fixture.requests, (
                                [{"tenant_id": TENANT, "delta_job_id": JOB}] if reaches_allocation else []
                            ))
                finally:
                    server.shutdown()
                    thread.join()


if __name__ == "__main__":
    unittest.main()
