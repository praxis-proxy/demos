# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

"""Mock metering service and mock model providers.

The metering service (:9140) is the metadata source: it says which provider
keys each caller is entitled to. The providers (:9141-9143) are the upstreams.
Each service records what it receives and serves it from /_requests, so a
scenario can check what arrived and what never did. Providers record a digest
of each credential header, not the value.

    python3 services.py metering|openai|anthropic|local
"""

import hashlib
import json
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOKEN = "metering-service-demo-token"

lock = threading.Lock()
requests = []


def entitled(openai, anthropic=None, access=True):
    """A record with both shapes: a flat list and a per-provider map."""
    aliases = {}
    if openai is not None:
        aliases["openai"] = openai
    if anthropic is not None:
        aliases["anthropic"] = anthropic
    flat = []
    for value in aliases.values():
        flat.extend(value if isinstance(value, list) else [value])
    return {"hasAccess": access, "credentials": flat, "providerKeyAliases": aliases}


INITIAL = {
    "alice": entitled("openai_daybreak", "anthropic_default"),
    "bob": entitled("openai_default", "anthropic_default"),
    "carol": entitled(None, "anthropic_default"),
    "dave": entitled(["openai_default", "openai_daybreak"]),
    "erin": entitled("daybreak"),
    "frank": entitled("openai_default", access=False),
}
entitlements = json.loads(json.dumps(INITIAL))


def digest(value):
    """First 12 hex digits of the value's SHA-256, or None."""
    if value is None:
        return None
    return hashlib.sha256(value.encode()).hexdigest()[:12]


class Handler(BaseHTTPRequestHandler):
    """Receipts and JSON replies shared by every service."""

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

    def body(self):
        length = int(self.headers.get("Content-Length", 0))
        return self.rfile.read(length) if length else b""

    def record(self, **fields):
        with lock:
            requests.append({"method": self.command, "path": self.path, **fields})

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


class Metering(Handler):
    """GET /v1/entitlements/<id>; PUT /_entitlements/<id> replaces one record,
    and POST /_reset restores them all."""

    def do_GET(self):
        if self.control():
            return
        authorized = self.headers.get("Authorization") == f"Bearer {TOKEN}"
        self.record(authorized=authorized)
        if not authorized:
            self.reply(401, {"error": "unauthorized"})
            return
        name = self.path.rsplit("/", 1)[-1]
        with lock:
            record = entitlements.get(name)
        if record is None:
            self.reply(404, {"error": "no such subscriber"})
        else:
            self.reply(200, record)

    def do_PUT(self):
        name = self.path.rsplit("/", 1)[-1]
        if not self.path.startswith("/_entitlements/") or name not in entitlements:
            self.reply(404, {"error": "not found"})
            return
        record = json.loads(self.body())
        with lock:
            entitlements[name] = record
        self.reply(200, record)

    def do_POST(self):
        if self.path != "/_reset":
            self.reply(404, {"error": "not found"})
            return
        with lock:
            entitlements.clear()
            entitlements.update(json.loads(json.dumps(INITIAL)))
        self.reply(200, {})


class Provider(Handler):
    """An OpenAI-style completion endpoint that records the credential it got."""

    name = "provider"

    def do_POST(self):
        bearer = self.headers.get("Authorization")
        if bearer is not None and bearer.startswith("Bearer "):
            bearer_key = bearer[len("Bearer "):]
        else:
            bearer_key = bearer
        try:
            model = json.loads(self.body() or b"{}").get("model")
        except ValueError:
            model = None
        self.record(
            model=model,
            authorization=bearer is not None,
            authorization_scheme=bearer.split(" ", 1)[0] if bearer else None,
            authorization_digest=digest(bearer_key),
            x_api_key=self.headers.get("x-api-key") is not None,
            x_api_key_digest=digest(self.headers.get("x-api-key")),
        )
        self.reply(200, {
            "object": "chat.completion",
            "model": model,
            "provider": self.name,
            "choices": [{"index": 0, "message": {"role": "assistant", "content": f"hello from {self.name}"}}],
        })

    def do_GET(self):
        if not self.control():
            self.reply(404, {"error": "not found"})


def provider(name):
    return type(name.title(), (Provider,), {"name": name})


SERVICES = {
    "metering": (9140, Metering),
    "openai": (9141, provider("openai")),
    "anthropic": (9142, provider("anthropic")),
    "local": (9143, provider("local")),
}

if __name__ == "__main__":
    port, handler = SERVICES[sys.argv[1]]
    ThreadingHTTPServer(("127.0.0.1", port), handler).serve_forever()
