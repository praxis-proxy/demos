#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

"""Keyed LLM proxy in front of ollama-b (stdlib only): the "provider API" that wants a credential.

Every request except /healthz and /debug/* must carry a provider credential, as `x-api-key: <key>` or
`Authorization: Bearer <key>` (whichever the policy's `present:` strategy writes). Accepted keys are the CURRENT values of the
keys in Secret ppe/provider-credentials, read through the Kubernetes API (so a rotation is seen at once; the previous value
of a rotated key is also accepted for ROTATION_GRACE_SECS, default 150 s, because the gateway re-reads its mounted copy
only after the kubelet projects it). Missing or wrong credential -> 401 (OpenAI-style error). Valid -> the request is forwarded
UNCHANGED to ollama (minus the credential headers) and the real response is passed through untouched.

Fail-closed staleness bound: when Secret reads keep failing, the last loaded key-set is accepted only for
KEYS_MAX_STALE_SECS (default 300 s) past its last successful read — then every credential-bearing request answers
503 instead. Without the bound a superseded key could stay valid for as long as the read failure lasts; with it, the
worst case is a bounded window (the kubelet projects a rotated Secret within ~1 min, so the bound sits well above
the normal refresh cadence and never trips in healthy operation).

  GET  /debug/last    last 20 requests: time, method, path, model, auth verdict, which header carried the key,
                      presence + 10-char sha256 fingerprint of `authorization` and `x-api-key` (never the value),
                      and the x-maas-* / x-ai-* / x-praxis-* headers that arrived
  POST /debug/reset   clear the log
  GET  /healthz
"""
import hashlib, http.client, json, os, ssl, threading, time, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

UPSTREAM = (os.environ.get("UPSTREAM_HOST", "ollama-b.providers.svc.cluster.local"), int(os.environ.get("UPSTREAM_PORT", "11434")))
SECRET_NS, SECRET_NAME = os.environ.get("SECRET_NS", "ppe"), os.environ.get("SECRET_NAME", "provider-credentials")
GRACE = float(os.environ.get("ROTATION_GRACE_SECS", "150"))
# Max age of the loaded key-set without a successful re-read before the proxy
# stops accepting anything (503): a superseded key must not stay valid for an
# unbounded disruption. 300 s sits above the kubelet's ~1-minute Secret
# projection cadence (and the gateway's 60 s re-read), so healthy rotation
# never trips it.
MAX_STALE = float(os.environ.get("KEYS_MAX_STALE_SECS", "300"))
SA = "/var/run/secrets/kubernetes.io/serviceaccount"
LOG, LOCK = [], threading.Lock()
KEYS = {"at": 0.0, "current": {}, "previous": {}}   # key name -> value ; previous: key name -> (value, until)
HOP = {"connection", "keep-alive", "transfer-encoding", "te", "trailer", "upgrade", "proxy-authorization", "proxy-authenticate"}
WATCH = ("x-maas-", "x-ai-", "x-praxis", "x-forwarded", "x-request-id")


class StaleKeys(RuntimeError):
    """The loaded key-set is older than KEYS_MAX_STALE_SECS without a successful read."""


def fp(v):
    return hashlib.sha256(v.encode()).hexdigest()[:10]


def read_secret():
    import base64
    tok = open(f"{SA}/token").read().strip()
    ctx = ssl.create_default_context(cafile=f"{SA}/ca.crt")
    url = f"https://{os.environ['KUBERNETES_SERVICE_HOST']}:{os.environ.get('KUBERNETES_SERVICE_PORT', '443')}/api/v1/namespaces/{SECRET_NS}/secrets/{SECRET_NAME}"
    with urllib.request.urlopen(urllib.request.Request(url, headers={"Authorization": f"Bearer {tok}"}), timeout=3, context=ctx) as r:
        data = json.load(r).get("data", {})
    return {k: base64.b64decode(v).decode().strip("\n") for k, v in data.items()}


def accepted_keys():
    with LOCK:
        if time.time() - KEYS["at"] > 1.0:
            try:
                fresh = read_secret()
                now = time.time()   # sampled AFTER the blocking read: the refresh clock starts here
                for k, v in KEYS["current"].items():
                    if fresh.get(k) != v:
                        KEYS["previous"][k] = (v, now + GRACE)
                KEYS["current"], KEYS["at"] = fresh, now
            except Exception as e:  # keep the last known keys; never fail open
                print(f"secret read failed: {e}", flush=True)
        # Staleness bound: sample the clock AFTER the lock wait and the
        # blocking refresh — a request entering at cache age 299 s that spends
        # 3 s in a failed read must fail the bound at 302 s, not pass it
        # against an entry-time sample (lock contention extends the overrun
        # further). The same sample governs previous-key expiry, so a grace
        # key that lapses during the read stops being accepted too. A key-set
        # older than MAX_STALE without a successful re-read fails closed, so
        # a superseded key cannot outlive a lasting read failure (grace keys
        # included).
        now = time.time()
        if now - KEYS["at"] > MAX_STALE:
            raise StaleKeys(f"no successful Secret read for {int(now - KEYS['at'])}s (bound {int(MAX_STALE)}s); failing closed")
        vals = set(KEYS["current"].values())
        vals |= {v for v, until in KEYS["previous"].values() if until > now}
        return {v for v in vals if v}


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"

    def _json(self, code, obj):
        d = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(d)))
        self.end_headers()
        self.wfile.write(d)

    def _handle(self):
        if self.path == "/healthz":
            return self._json(200, {"status": "ok"})
        if self.path == "/debug/last":
            with LOCK:
                return self._json(200, {"requests": LOG})
        if self.path == "/debug/reset":
            with LOCK:
                LOG.clear()
            return self._json(200, {"ok": True})
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n) if n else b""
        try:
            model = json.loads(body).get("model") if body else None
        except ValueError:
            model = None
        auth, xkey = self.headers.get("Authorization"), self.headers.get("x-api-key")
        presented = []
        if xkey:
            presented.append(("x-api-key", xkey))
        if auth and auth.lower().startswith("bearer "):
            presented.append(("authorization", auth[7:].strip()))
        try:
            keys = accepted_keys()
        except StaleKeys as e:
            return self._json(503, {"error": {"message": f"keyed-ollama: {e}", "type": "server_error", "code": "key_source_stale"}})
        via = next((h for h, v in presented if v in keys), None)
        creds = {}
        if auth is not None:
            creds["authorization"] = {"present": True, "fingerprint": fp(auth)}
        if xkey is not None:
            creds["x-api-key"] = {"present": True, "fingerprint": fp(xkey)}
        with LOCK:
            LOG.append({"t": time.strftime("%H:%M:%S"), "method": self.command, "path": self.path, "model": model,
                        "auth_ok": via is not None, "accepted_via": via, "credential_headers": creds,
                        "headers": {k: v for k, v in self.headers.items() if k.lower().startswith(WATCH)}})
            del LOG[:-20]
        if via is None:
            return self._json(401, {"error": {"message": "keyed-ollama: missing or invalid provider API key", "type": "invalid_request_error", "code": "invalid_api_key"}})
        c = http.client.HTTPConnection(*UPSTREAM, timeout=600)
        hdrs = {k: v for k, v in self.headers.items() if k.lower() not in HOP | {"host", "authorization", "x-api-key"}}
        c.request(self.command, self.path, body=body or None, headers=hdrs)
        r = c.getresponse()
        self.send_response(r.status)
        for k, v in r.getheaders():
            if k.lower() not in HOP:
                self.send_header(k, v)
        self.send_header("X-Keyed-Ollama", "accepted")
        self.end_headers()
        while True:
            chunk = r.read(4096) if r.getheader("content-length") else r.read1(4096)
            if not chunk:
                break
            self.wfile.write(chunk)
            self.wfile.flush()

    do_GET = do_POST = do_PUT = do_DELETE = _handle

    def log_message(self, fmt, *args):
        print("%s %s" % (self.address_string(), fmt % args), flush=True)


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", int(os.environ.get("PORT", "8080"))), H).serve_forever()
