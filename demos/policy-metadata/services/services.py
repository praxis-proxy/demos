# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

"""Mock account service and reports API.

The account service (:9130) is the metadata source. The reports API (:9131) is
the protected upstream. Each records the requests it receives and serves them
from /_requests, so a scenario can check what arrived and what never did.

    python3 services.py account|reports
"""

import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOKEN = "account-service-demo-token"
SLOW_ACCOUNT_SECONDS = 2

lock = threading.Lock()
requests = []
accounts = {
    "alice": {"active": True, "tier": "gold"},
    "bob": {"active": False, "tier": "gold"},
    "carol": {"active": True, "tier": "free"},
    "dave": {"active": True, "tier": "gold"},
}


class Handler(BaseHTTPRequestHandler):
    """Receipts and JSON replies shared by both services."""

    def reply(self, status, body):
        payload = json.dumps(body).encode()
        try:
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
        except (BrokenPipeError, ConnectionResetError):
            pass  # the gateway gave up on a slow answer

    def record(self, **fields):
        with lock:
            requests.append({"path": self.path, **fields})

    def control(self):
        """Serve a receipt endpoint. Returns whether it did."""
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


class Account(Handler):
    """GET /v1/accounts/<id>, plus PUT /_accounts/<id> to change one."""

    def do_GET(self):
        if self.control():
            return
        authorized = self.headers.get("Authorization") == f"Bearer {TOKEN}"
        self.record(authorized=authorized)
        if not authorized:
            self.reply(401, {"error": "unauthorized"})
            return
        name = self.path.rsplit("/", 1)[-1]
        if name == "dave":
            time.sleep(SLOW_ACCOUNT_SECONDS)
        with lock:
            account = dict(accounts.get(name, {}))
        if account:
            self.reply(200, account)
        else:
            self.reply(404, {"error": "no such account"})

    def do_PUT(self):
        name = self.path.rsplit("/", 1)[-1]
        if not self.path.startswith("/_accounts/") or name not in accounts:
            self.reply(404, {"error": "not found"})
            return
        length = int(self.headers.get("Content-Length", 0))
        change = json.loads(self.rfile.read(length))
        with lock:
            accounts[name].update(change)
            account = dict(accounts[name])
        self.reply(200, account)


class Reports(Handler):
    """The protected API. Echoes the headers policy is responsible for."""

    def do_GET(self):
        if self.control():
            return
        tier = self.headers.get("X-Account-Tier")
        self.record(tier=tier, authorization=self.headers.get("Authorization"))
        self.reply(200, {"report": "q3-revenue", "tier": tier})


SERVICES = {"account": (9130, Account), "reports": (9131, Reports)}

if __name__ == "__main__":
    port, handler = SERVICES[sys.argv[1]]
    ThreadingHTTPServer(("127.0.0.1", port), handler).serve_forever()
