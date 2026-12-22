#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

"""Mock MaaS API for the demo environment (stdlib only).

POST /internal/v1/api-keys/validate     {"key": "sk-oai-..."}
    -> 200 {"valid": bool, "userId", "username", "groups": [...], "keyId", "keyName", "subscription"}
POST /internal/v1/subscriptions/select  {"groups": [...], "username": "...", "requestedSubscription": "", "requestedModel": ""}
    -> 200 {"name" (= spec.id, e.g. SUBID1), "crName", "namespace", "phase", "accessAllowed", "credentials" (declared secret
       names the subscription may use), "resolvedModel", "deletionTimestamp", "error", "message", "tokenRateLimits"}
GET  /health
GET  /debug/subscriptions               what the server currently sees (the live CR list, or the static
                                         fixture table in fixture-only mode; 503 when a live read fails —
                                         the default mode never serves the fixtures)
GET  /debug/calls                       per-endpoint call counters + the last 50 requests
POST /debug/reset                       clear counters

API keys come from a JSON file (default /etc/maas/api-keys.json, mounted from a ConfigMap).
Subscriptions come in TWO EXCLUSIVE MODES, never a hybrid:
  - default (live): the mock reads the Kubernetes API (maas.opendatahub.io Subscription CRs) with a short
    cache, and a failed read FAILS CLOSED — select answers 503 (the gateway's on_error: fail then denies):
    an unavailable authority is not an affirmative grant, and a live withdrawal can never be resurrected
    from the fixture table, because live mode never consults it.
  - MAAS_FIXTURE_FALLBACK=1 (off by default; the demo's manifests do not set it): fixture-ONLY mode — the
    static table in the same ConfigMap (subscriptions-fallback.json) is the entire authority and the
    cluster is NEVER read.
The deployment is therefore either live+fail-closed or fixture-only, and a Kubernetes API read failure can
never turn one into the other. /debug/subscriptions says which ("source": "kubernetes-api" or "static").
"""
import json, os, ssl, threading, time, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KEYS_FILE = os.environ.get("MAAS_KEYS_FILE", "/etc/maas/api-keys.json")
FALLBACK_FILE = os.environ.get("MAAS_SUBS_FALLBACK_FILE", "/etc/maas/subscriptions-fallback.json")
SA_DIR = "/var/run/secrets/kubernetes.io/serviceaccount"
CACHE_TTL = float(os.environ.get("MAAS_SUBS_TTL", "2"))
CR_PATH = "/apis/maas.opendatahub.io/v1alpha1/namespaces/" + os.environ.get("MAAS_NAMESPACE", "maas") + "/subscriptions"
# Fixture-ONLY mode (a fixture-only demo sets it on the mock's Deployment):
# MAAS_FIXTURE_FALLBACK=1 serves the static table and never reads the live
# CRs. Off by default: the mock then reads live and fails closed (503) on a
# read failure. The two modes never mix.
FIXTURE_FALLBACK = os.environ.get("MAAS_FIXTURE_FALLBACK", "").lower() in ("1", "true", "yes")

LOCK = threading.Lock()
COUNTS = {}
RECENT = []
_cache = {"at": 0.0, "subs": [], "source": "none"}


class LiveReadError(RuntimeError):
    """The live Subscription CR read failed (live mode fails closed; the mock never serves fixtures)."""


def log_call(path, body):
    with LOCK:
        COUNTS[path] = COUNTS.get(path, 0) + 1
        RECENT.append({"t": time.strftime("%H:%M:%S"), "path": path, "body": body})
        del RECENT[:-50]


def load_json(path):
    with open(path) as f:
        return json.load(f)


def live_subscriptions():
    with open(f"{SA_DIR}/token") as f:
        token = f.read().strip()
    ctx = ssl.create_default_context(cafile=f"{SA_DIR}/ca.crt")
    host, port = os.environ["KUBERNETES_SERVICE_HOST"], os.environ.get("KUBERNETES_SERVICE_PORT", "443")
    req = urllib.request.Request(f"https://{host}:{port}{CR_PATH}", headers={"Authorization": f"Bearer {token}"})
    with urllib.request.urlopen(req, timeout=3, context=ctx) as r:
        items = json.load(r)["items"]
    return [normalize(i) for i in items]


def normalize(cr):
    spec, meta, status = cr.get("spec", {}), cr.get("metadata", {}), cr.get("status", {})
    owner = spec.get("owner", {})
    return {
        "name": spec.get("id") or meta["name"],
        "crName": meta["name"],
        "credentials": spec.get("credentials", []),
        "namespace": meta.get("namespace", ""),
        "deletionTimestamp": meta.get("deletionTimestamp", ""),
        "phase": status.get("phase", "Active"),
        "priority": spec.get("priority", 0),
        "groups": [g["name"] if isinstance(g, dict) else g for g in owner.get("groups", [])],
        "users": owner.get("users", []),
        "modelRefs": spec.get("modelRefs", []),
    }


def subscriptions():
    # Two exclusive modes, never a hybrid (see the module docstring). Default:
    # live CRs, fail closed — a read failure raises LiveReadError (select then
    # answers 503 and the gateway's on_error: fail denies), and the fixture
    # table is never consulted. MAAS_FIXTURE_FALLBACK=1: fixture-ONLY — the
    # mock never reads the cluster, so a Kubernetes API read failure can never
    # resurrect a withdrawn grant as a successful response.
    if FIXTURE_FALLBACK:
        return [normalize(i) for i in load_json(FALLBACK_FILE)["items"]], "static"
    now = time.time()
    with LOCK:
        if now - _cache["at"] < CACHE_TTL:
            return _cache["subs"], _cache["source"]
    try:
        subs, source = live_subscriptions(), "kubernetes-api"
    except Exception as e:  # noqa: BLE001
        # Fail closed: an unreachable Kubernetes API must not resurrect a
        # withdrawn entitlement from the fixture table (the fixtures are a
        # separate mode, not an outage fallback).
        raise LiveReadError(f"subscription CR read failed: {e}") from e
    with LOCK:
        _cache.update(at=now, subs=subs, source=source)
    return subs, source


def _find_ref(sub, names):
    for m in sub["modelRefs"]:
        name = m.get("name", "")
        if names & {name, f"{m.get('namespace', sub['namespace'])}/{name}"}:
            return m
    return None


def model_ref(sub, requested):
    # Exact match first, across ALL refs: a CR listing both `llama3.2` and
    # `llama3.2:1b` must select the tagged ref for a tagged request. Only
    # when no exact match exists does a `:tag` spelling fall back to the
    # base name, mirroring how real MaaS modelRefs resolve deployments.
    ref = _find_ref(sub, {requested})
    if ref is None and ":" in requested:
        ref = _find_ref(sub, {requested.rsplit(":", 1)[0]})
    return ref


def validate(body):
    key = (body or {}).get("key", "")
    entry = load_json(KEYS_FILE).get("keys", {}).get(key)
    if not entry:
        return {"valid": False, "reason": "key not found"}
    if entry.get("revoked"):
        return {"valid": False, "reason": "key revoked"}
    return {
        "valid": True,
        "userId": entry["userId"],
        "username": entry["username"],
        "groups": entry["groups"],
        "keyId": entry["keyId"],
        "keyName": entry["keyName"],
        "subscription": entry.get("subscription", ""),
    }


def select(body):
    body = body or {}
    groups, user = set(body.get("groups") or []), body.get("username", "")
    requested, model = body.get("requestedSubscription", ""), body.get("requestedModel", "")
    subs, _ = subscriptions()
    owned = [s for s in subs if groups & set(s["groups"]) or user in s["users"]]
    if requested:
        owned = [s for s in owned if s["name"] == requested]
        if not owned:
            return err("access_denied", f"subscription {requested} not found or not accessible to {user}")
    elif not owned:
        return err("no_subscription", f"no subscription for {user}")
    if model:
        owned = [s for s in owned if model_ref(s, model)]
        if not owned:
            return err("model_not_in_subscription", f"model {model} is not in the selected subscription")
    if len(owned) > 1:
        owned.sort(key=lambda s: -s["priority"])
        if not requested and owned[0]["priority"] == owned[1]["priority"]:
            return err("multiple_subscriptions", "multiple subscriptions match; specify x-maas-subscription")
    s = owned[0]
    ref = model_ref(s, model) if model else None
    return {
        "name": s["name"], "crName": s["crName"], "namespace": s["namespace"], "phase": s["phase"],
        "accessAllowed": s["phase"] in ("Active", "Degraded") and not s["deletionTimestamp"],
        "credentials": s["credentials"],
        "deletionTimestamp": s["deletionTimestamp"], "resolvedModel": ref["name"] if ref else model,
        "error": "", "message": "", "tokenRateLimits": (ref or {}).get("tokenRateLimits", []),
    }


def err(code, message):
    return {"name": "", "namespace": "", "phase": "", "accessAllowed": False, "credentials": [], "deletionTimestamp": "",
            "resolvedModel": "", "error": code, "message": message}


class H(BaseHTTPRequestHandler):
    def _send(self, code, obj):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _body(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        try:
            return json.loads(raw) if raw else {}
        except ValueError:
            return None

    def do_GET(self):
        if self.path == "/health":
            return self._send(200, {"status": "ok"})
        if self.path == "/debug/subscriptions":
            try:
                subs, source = subscriptions()
            except LiveReadError as e:
                return self._send(503, {"source": "unavailable", "items": [], "error": str(e)})
            return self._send(200, {"source": source, "items": subs})
        if self.path == "/debug/calls":
            with LOCK:
                return self._send(200, {"counts": COUNTS, "recent": RECENT})
        self._send(404, {"error": "not found"})

    def do_POST(self):
        body = self._body()
        if self.path == "/debug/reset":
            with LOCK:
                COUNTS.clear(); RECENT.clear()
            return self._send(200, {"ok": True})
        if body is None:
            return self._send(400, {"error": "invalid json"})
        if self.path == "/internal/v1/api-keys/validate":
            shown = dict(body); shown["key"] = (shown.get("key") or "")[:16] + "..."
            log_call(self.path, shown)
            return self._send(200, validate(body))
        if self.path == "/internal/v1/subscriptions/select":
            log_call(self.path, body)
            try:
                result = select(body)
            except LiveReadError as e:
                # Fail closed: the gateway's on_error: fail denies on the 503,
                # so an unreachable authority can never grant entitlement.
                return self._send(503, {"error": "subscription_source_unavailable", "message": str(e)})
            return self._send(200, result)
        self._send(404, {"error": "not found"})

    def log_message(self, fmt, *args):
        print("%s %s" % (self.address_string(), fmt % args), flush=True)


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", int(os.environ.get("PORT", "8080"))), H).serve_forever()
