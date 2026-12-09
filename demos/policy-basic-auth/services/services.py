# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

"""Mock legacy app and verification service.

The legacy app (:9140) is the protected upstream. It trusts the username the
gateway sends in x-remote-user, as an app behind Basic trusts REMOTE_USER. The
verification service (:9141) checks a username and password for step 3. Each
records the requests it receives and serves them from /_requests, so a scenario
can check what arrived and what never did.

The verifier compares plaintext passwords and records only whether a password
arrived, never the password itself. A real service stores hashes, spends equal
work on unknown users, and applies its own failure limit.

    python3 services.py app|verify
"""

import json
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

lock = threading.Lock()
requests = []
users = {
    "alice": {"password": "wonderland-7", "roles": ["admin"], "valid": True},
    "bob": {"password": "builder-42", "roles": ["viewer"], "valid": True},
}


class Handler(BaseHTTPRequestHandler):
    def reply(self, status, body):
        payload = json.dumps(body).encode()
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def record(self, **fields):
        with lock:
            requests.append({"path": self.path, **fields})

    def body(self):
        length = int(self.headers.get("Content-Length", 0))
        return self.rfile.read(length) if length else b""

    def control(self):
        """Serve the receipt endpoint. Returns whether it did."""
        if self.path == "/_requests":
            with lock:
                body = list(requests)
            self.reply(200, body)
            return True
        return False

    def do_DELETE(self):
        if self.path != "/_requests":
            self.reply(404, {"error": "not found"})
            return
        with lock:
            requests.clear()
        self.reply(200, {})

    def log_message(self, *_args):
        pass


class App(Handler):
    """The legacy app. Answers any path and records who it was told is calling."""

    def serve(self):
        if self.control():
            return
        self.body()
        user = self.headers.get("X-Remote-User")
        self.record(
            method=self.command,
            user=user,
            authorization="Authorization" in self.headers,
        )
        self.reply(200, {"hello": user, "path": self.path})

    do_GET = serve
    do_POST = serve


class Verify(Handler):
    """POST /v1/basic, plus PUT /_users/<id> to change a user's verdict."""

    def do_GET(self):
        if not self.control():
            self.reply(404, {"error": "not found"})

    def do_POST(self):
        if self.path != "/v1/basic":
            self.reply(404, {"error": "not found"})
            return
        try:
            credential = json.loads(self.body())
        except ValueError:
            self.reply(400, {"error": "not json"})
            return
        user_id = credential.get("user_id")
        password = credential.get("password")
        self.record(user_id=user_id, password_received=isinstance(password, str) and password != "")
        with lock:
            user = dict(users.get(user_id, {}))
        if user and user["valid"] and password == user["password"]:
            self.reply(200, {"valid": True, "roles": user["roles"]})
        else:
            self.reply(200, {"valid": False})

    def do_PUT(self):
        name = self.path.removeprefix("/_users/")
        if name == self.path or name not in users:
            self.reply(404, {"error": "not found"})
            return
        try:
            change = json.loads(self.body())
        except ValueError:
            self.reply(400, {"error": "not json"})
            return
        with lock:
            users[name].update({k: v for k, v in change.items() if k == "valid"})
            verdict = users[name]["valid"]
        self.reply(200, {"user": name, "valid": verdict})


SERVICES = {"app": (9140, App), "verify": (9141, Verify)}

if __name__ == "__main__":
    port, handler = SERVICES[sys.argv[1]]
    ThreadingHTTPServer(("127.0.0.1", port), handler).serve_forever()
