#!/usr/bin/env python3
"""Mock model backend for the token rate-limit demo.

Stands in for a shared LLM inference service so the demo is deterministic and
needs no API key or GPU. It answers one OpenAI-shaped endpoint:

    POST /v1/chat/completions   -> a canned reply with PROGRAMMED token usage

The token usage is never random. The caller programs it per request with a
demo-only header, so the verification can predict every counter:

    X-Mock-Total-Tokens: <n>      report usage.total_tokens = n
    X-Mock-Total-Tokens: 0        report usage.total_tokens = 0
    X-Mock-Total-Tokens: none     report a completion with no `usage` at all
    X-Mock-Status: <code>         answer with this HTTP status instead (e.g. 500)

With no header the model reports DEFAULT_TOKENS. These headers are test input to
this fixture only: the gateway never reads them, and they are never a limit key.

Anything that reaches this backend was already ADMITTED by the gateway's rate
limiter, so the backend also proves dispatch: it records a receipt per request it
served, in total and per model, and exposes control endpoints the verification
reads.

    GET  /__count   -> 200 {"served": N, "by_model": {...}}   (does not count itself)
    POST /__reset   -> 200 {"served": 0, "by_model": {}}

Configuration (env):
    MODEL_BIND   bind address (default 0.0.0.0, for the container)
    MODEL_PORT   listen port  (default 9101)
"""

import json
import os
from http.server import BaseHTTPRequestHandler, HTTPServer

BIND = os.environ.get("MODEL_BIND", "0.0.0.0")
PORT = int(os.environ.get("MODEL_PORT", "9101"))
DEFAULT_TOKENS = 10

_by_model = {}


def _served():
    return sum(_by_model.values())


def _usage(total):
    prompt = total // 2
    return {"prompt_tokens": prompt, "completion_tokens": total - prompt, "total_tokens": total}


class Model(BaseHTTPRequestHandler):
    def _read_json(self):
        try:
            n = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(n) if n > 0 else b""
            return json.loads(raw or b"{}")
        except Exception:
            return {}

    def _json(self, status, payload):
        body = (json.dumps(payload) + "\n").encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.split("?", 1)[0] == "/__count":
            self._json(200, {"served": _served(), "by_model": _by_model})
        else:
            self.send_error(404, "not found")

    def do_POST(self):
        path = self.path.split("?", 1)[0]
        if path == "/__reset":
            _by_model.clear()
            self._json(200, {"served": 0, "by_model": {}})
            return
        if path != "/v1/chat/completions":
            self.send_error(404, "not found")
            return

        model = str(self._read_json().get("model", "unknown"))
        # Every request that reaches the model leaves a receipt, even a failing one.
        _by_model[model] = _by_model.get(model, 0) + 1

        status = int(self.headers.get("X-Mock-Status", "200"))
        if status != 200:
            print(f"INFERENCE failed: model={model} status={status}", flush=True)
            self._json(status, {"error": {"message": "mock model failure"}})
            return

        tokens = self.headers.get("X-Mock-Total-Tokens", str(DEFAULT_TOKENS))
        payload = {
            "id": "chatcmpl-mock",
            "object": "chat.completion",
            "model": model,
            "choices": [
                {"index": 0, "message": {"role": "assistant", "content": "Ticket triaged."}, "finish_reason": "stop"}
            ],
        }
        if tokens != "none":
            payload["usage"] = _usage(int(tokens))
        print(f"INFERENCE served: model={model} tokens={tokens} (total={_served()})", flush=True)
        self._json(200, payload)

    def log_message(self, *_args):  # inferences are logged explicitly above
        pass


if __name__ == "__main__":
    HTTPServer((BIND, PORT), Model).serve_forever()
