#!/usr/bin/env python3
"""Keenetic NDMS RCI mock for genkan dev and tests.

Serves the pieces of the /rci/ API the keenetic enforcer (tickets 02-05)
talks to, with NDMS-shaped challenge-response auth, so the enforcer can be
developed without a physical router:

  POST /auth          401 + X-NDM-Realm / X-NDM-Challenge, then
                      {"login": ..., "password": sha256(challenge + md5("login:realm:password"))}
                      returns a session cookie, exactly as keencli does it.
  POST /rci/          NDMS request object. Canned answers for:
                      ["show","ip","hotspot","list"]   registered devices
                      ["show","ip","hotspot","profile"] per-device internet policy
                      {"ip":{"hotspot":{"profile":{...}}}}  set a device policy
                      ["monitor","ip","traffic"]      per-client rx/tx bytes
  GET  /healthz       mock-only extension, for dev-env-check and the test suite.
  KEENETIC_MOCK_REQUEST_LOG=<file>  mock-only extension: append every /auth
                      and /rci/ request to <file> as one JSON line each, so a
                      test can assert the call sequence, not just final state.

Canned data is fictional on purpose: TEST-NET IPs (192.0.2.0/24) and
locally-administered MACs, so nothing in this file is a real household value.

Only the Python standard library is used, so the container image stays slim
and the mock can also run on the host (python3 tools/keenetic-rci-mock/mock.py)
when docker is not wanted. Credentials default to admin:admin, overridable
with KEENETIC_MOCK_LOGIN / KEENETIC_MOCK_PASSWORD.
"""
import hashlib
import json
import os
import secrets
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

REALM = os.environ.get("KEENETIC_MOCK_REALM", "Keenetic Giga (genkan mock)")
LOGIN = os.environ.get("KEENETIC_MOCK_LOGIN", "admin")
PASSWORD = os.environ.get("KEENETIC_MOCK_PASSWORD", "admin")
BIND = os.environ.get("KEENETIC_MOCK_BIND", "0.0.0.0")
PORT = int(os.environ.get("KEENETIC_MOCK_PORT", "8080"))

# Fictional registered devices (NDMS "ip hotspot list" shape, trimmed to what
# genkan needs: identity, address, current internet policy).
DEVICES = [
    {"name": "laptop", "mac": "02:42:ac:11:00:01", "ip": "192.0.2.11",
     "internet": "allow"},
    {"name": "phone", "mac": "02:42:ac:11:00:02", "ip": "192.0.2.12",
     "internet": "deny"},
    {"name": "console", "mac": "02:42:ac:11:00:03", "ip": "192.0.2.13",
     "internet": "allow"},
]

# Optional device-list override for dev and tests: KEENETIC_MOCK_DEVICES points
# at a JSON file shaped exactly like DEVICES above. Real NDMS has no such
# thing, obviously; it exists so a test can play "the parent renamed a device
# on the router" or "a new device registered" by restarting the mock with a
# different file, without forking the canned data (used by
# test/keenetic-import-test.sh).
if os.environ.get("KEENETIC_MOCK_DEVICES"):
    with open(os.environ["KEENETIC_MOCK_DEVICES"], encoding="utf-8") as _f:
        DEVICES = json.load(_f)

# Per-client counters in bytes; bumped a little on every read so tests can
# see both "device moved traffic" and "device is idle" without waiting.
TRAFFIC = {d["mac"]: {"rxbytes": 1024, "txbytes": 512} for d in DEVICES}

# Optional request log (mock-only extension, like /healthz): when
# KEENETIC_MOCK_REQUEST_LOG names a file, every /auth and /rci/ request is
# appended to it as one JSON line, so a test can assert the CALL SEQUENCE the
# enforcer made (auth first, then the policy set, then the policy set back)
# and not just the state the router ended in. Off by default; nothing in the
# mock answers differently because of it.
REQLOG = os.environ.get("KEENETIC_MOCK_REQUEST_LOG", "")

# One outstanding challenge per pending login is enough for a dev mock:
# the NDMS client answers immediately, and a fresh 401 replaces it.
challenge = None
sessions = set()


def logevent(kind, **fields):
    if not REQLOG:
        return
    with open(REQLOG, "a", encoding="utf-8") as f:
        f.write(json.dumps({"kind": kind, **fields}) + "\n")


def expected_hash(ch):
    """What a correct client sends: sha256(challenge + md5(login:realm:password))."""
    inner = hashlib.md5(f"{LOGIN}:{REALM}:{PASSWORD}".encode()).hexdigest()
    return hashlib.sha256((ch + inner).encode()).hexdigest()


class Handler(BaseHTTPRequestHandler):
    server_version = "ndm_mock/1.0"

    def log_message(self, fmt, *args):  # keep test output readable
        pass

    def _send(self, code, body=None, extra=None):
        payload = b"" if body is None else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if payload:
            self.wfile.write(payload)

    def do_GET(self):
        # /healthz is a mock-only extension: real NDMS has no health endpoint,
        # but the harness needs one liveness probe that never requires auth.
        if self.path == "/healthz":
            self._send(200, {"ok": True, "devices": len(DEVICES)})
        else:
            self._send(404, {"error": "not found"})

    def _read_body(self):
        length = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(length) if length else b""
        try:
            return json.loads(raw)
        except (ValueError, UnicodeDecodeError):
            return None

    def _authed(self):
        token = self.headers.get("Cookie", "")
        token = token.split("ndm_auth=")[-1].split(";")[0] if "ndm_auth=" in token else ""
        return token in sessions

    def do_POST(self):
        global challenge
        if self.path == "/auth":
            body = self._read_body()
            if body is None:
                # First step of the handshake: issue a challenge. NDMS only
                # sends the realm and challenge as 401 headers, never in the
                # body, and the hash scheme comes from keencli.
                challenge = secrets.token_hex(16)
                logevent("auth-challenge")
                self._send(401, {"error": "unauthorized"},
                           {"X-NDM-Realm": REALM, "X-NDM-Challenge": challenge})
                return
            want = expected_hash(challenge or "")
            if body.get("login") == LOGIN and secrets.compare_digest(
                    str(body.get("password", "")), want):
                token = secrets.token_urlsafe(24)
                sessions.add(token)
                logevent("auth-ok")
                self._send(200, {"authenticated": True},
                           {"Set-Cookie": f"ndm_auth={token}; Path=/"})
            else:
                # NDMS re-challenges on a bad answer; do the same so a client
                # can retry without a fresh unauthenticated round trip.
                challenge = secrets.token_hex(16)
                logevent("auth-fail")
                self._send(401, {"error": "unauthorized"},
                           {"X-NDM-Realm": REALM, "X-NDM-Challenge": challenge})
            return

        if self.path == "/rci/":
            if not self._authed():
                logevent("rci-unauth")
                self._send(401, {"error": "unauthorized"})
                return
            req = self._read_body()
            self._rci(req)
            return

        self._send(404, {"error": "not found"})

    def _rci(self, req):
        # NDMS accepts either a path array (a query, e.g. ["show", ...]) or an
        # object (a command/set, e.g. {"ip": {...}}). Match on that shape.
        if isinstance(req, list):
            op = {"list": "list", "profile": "profile", "traffic": "traffic"}.get(
                req[-1] if req else "", "other")
            logevent("rci", op=op)
            if req == ["show", "ip", "hotspot", "list"]:
                self._send(200, {"list": [
                    {"name": d["name"], "mac": d["mac"], "ip": d["ip"]}
                    for d in DEVICES]})
                return
            if req == ["show", "ip", "hotspot", "profile"]:
                self._send(200, {"profile": {
                    d["mac"]: d["internet"] for d in DEVICES}})
                return
            if req == ["monitor", "ip", "traffic"]:
                stats = []
                for d in DEVICES:
                    t = TRAFFIC[d["mac"]]
                    # One quiet device in the canned data, so meter-style
                    # tests have an idle fixture without crafting state.
                    if d["name"] != "console":
                        t["rxbytes"] += 4096
                        t["txbytes"] += 2048
                    stats.append({"mac": d["mac"], **t})
                self._send(200, {"host": stats})
                return
        elif isinstance(req, dict):
            profile = req.get("ip", {}).get("hotspot", {}).get("profile")
            if isinstance(profile, dict):
                logevent("rci", op="set", policies=profile)
                known = {d["mac"]: d for d in DEVICES}
                for mac, policy in profile.items():
                    if mac not in known or policy not in ("allow", "deny"):
                        self._send(400, {"error": f"unknown mac or policy: {mac}"})
                        return
                for mac, policy in profile.items():
                    known[mac]["internet"] = policy
                self._send(200, {"profile": {
                    d["mac"]: d["internet"] for d in DEVICES}})
                return
        self._send(400, {"error": "unsupported request", "got": req})


if __name__ == "__main__":
    ThreadingHTTPServer((BIND, PORT), Handler).serve_forever()
