#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

"""Deterministic mock inference endpoint (OpenAI chat-completions shaped, stdlib only).

POST /v1/chat/completions   any body with "model"; answers a fixed reply whose usage is FIXED (default
                            prompt 100 + completion 500 = 600 total tokens), so token-budget tests are exact.
                            Overrides: header X-Mock-Usage-Total: <int> or body field "mock_total_tokens": <int>
                            (split 1:5 prompt:completion). "stream": true -> SSE; a final usage chunk is sent only
                            when stream_options.include_usage is true (like real servers).
GET  /v1/models             one model, "mockmodel"
GET  /healthz
GET  /debug/last            last 20 requests: method, path, model, and WHICH credential-ish headers arrived
                            (authorization / x-api-key / cookie as presence + 10-char sha256 fingerprint, never the value)
                            plus the x-maas-* / x-ai-* / x-forwarded-* headers verbatim: evidence for credential stripping.
POST /debug/reset
"""
import hashlib, json, os, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PROMPT = int(os.environ.get("USAGE_PROMPT", "100"))
COMPLETION = int(os.environ.get("USAGE_COMPLETION", "500"))
LOG, LOCK = [], threading.Lock()
CRED = ("authorization", "x-api-key", "cookie", "proxy-authorization")
WATCH = ("x-maas-", "x-ai-", "x-forwarded", "x-request-id", "x-praxis")


def fp(v):
    return hashlib.sha256(v.encode()).hexdigest()[:10]


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def _json(self, code, obj, extra=None):
        d = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(d)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(d)

    def do_GET(self):
        if self.path == "/healthz":
            return self._json(200, {"status": "ok"})
        if self.path == "/debug/last":
            with LOCK:
                return self._json(200, {"requests": LOG})
        if self.path.startswith("/v1/models"):
            return self._json(200, {"object": "list", "data": [{"id": "mockmodel", "object": "model", "owned_by": "mock"}]})
        self._json(404, {"error": "not found"})

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        if self.path == "/debug/reset":
            with LOCK:
                LOG.clear()
            return self._json(200, {"ok": True})
        try:
            body = json.loads(raw or b"{}")
        except ValueError:
            return self._json(400, {"error": {"message": "invalid json"}})
        creds = {h: {"present": True, "fingerprint": fp(self.headers[h])} for h in CRED if self.headers.get(h) is not None}
        seen = {k: v for k, v in self.headers.items() if k.lower().startswith(WATCH)}
        with LOCK:
            LOG.append({"t": time.strftime("%H:%M:%S"), "method": self.command, "path": self.path, "model": body.get("model"),
                        "credential_headers": creds, "headers": seen})
            del LOG[:-20]
        if self.path != "/v1/chat/completions":
            return self._json(404, {"error": {"message": "mock-model serves /v1/chat/completions only"}})
        total = None
        try:
            total = int(self.headers.get("X-Mock-Usage-Total") or body.get("mock_total_tokens") or 0) or None
        except ValueError:
            pass
        p, c = (total // 6, total - total // 6) if total else (PROMPT, COMPLETION)
        usage = {"prompt_tokens": p, "completion_tokens": c, "total_tokens": p + c}
        model = body.get("model", "mockmodel")
        base = {"id": "chatcmpl-mock", "created": int(time.time()), "model": model}
        if body.get("stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            def ev(o): self.wfile.write(b"data: " + json.dumps(o).encode() + b"\n\n"); self.wfile.flush()
            ev({**base, "object": "chat.completion.chunk", "choices": [{"index": 0, "delta": {"role": "assistant", "content": "mock reply"}}]})
            ev({**base, "object": "chat.completion.chunk", "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]})
            if (body.get("stream_options") or {}).get("include_usage"):
                ev({**base, "object": "chat.completion.chunk", "choices": [], "usage": usage})
            self.wfile.write(b"data: [DONE]\n\n"); self.wfile.flush()
            self.close_connection = True
            return
        self._json(200, {**base, "object": "chat.completion",
                         "choices": [{"index": 0, "message": {"role": "assistant", "content": "mock reply"}, "finish_reason": "stop"}],
                         "usage": usage})

    def log_message(self, fmt, *args):
        print("%s %s" % (self.address_string(), fmt % args), flush=True)


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", int(os.environ.get("PORT", "8080"))), H).serve_forever()
