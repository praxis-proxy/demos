#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Quick end-to-end sanity of whatever is deployed. Exit 1 if any check fails.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/lib/env.sh"
FAIL=0
chk() { # desc expected-code cmd...
  local d="$1" want="$2"; shift 2; local got; got="$(QUIET=1 "$@" 2>&1 | tail -1)"
  if [ "$got" = "$want" ]; then printf 'PASS %-62s %s\n' "$d" "$got"; else printf 'FAIL %-62s got %s want %s\n' "$d" "$got" "$want"; FAIL=1; fi
}
has() { $K get "$@" >/dev/null 2>&1; }
ready() { [ "$($K -n "$1" get deploy "$2" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 1 ]; }
chk "mock-maas health" 200 "$HERE/call.sh" maas-api
chk "mock-maas validates sk-oai-gold-alice" 200 "$HERE/call.sh" maas-api --path /internal/v1/api-keys/validate --data '{"key":"sk-oai-gold-alice"}'
chk "mock-model chat" 200 "$HERE/call.sh" mock-model --chat mockmodel
if has -n providers deploy/keyed-ollama; then
  # Through the sanctioned localhost port-forward: the toolbox path is
  # correctly blocked by keyed-ollama-gateway-only (PPE is the sole
  # pod-network path to the proxy), so the probe rides the same forward the
  # scenarios' debug reads use.
  kport="$(keyed_forward)"
  chk "keyed-ollama: no provider key -> 401" 401 curl -s -o /dev/null -w '%{http_code}' --max-time 8 \
    -X POST "http://localhost:${kport:-1}/v1/chat/completions" -H 'Content-Type: application/json' \
    -d '{"model":"llama3.2","messages":[{"role":"user","content":"hi"}]}'
fi
if has -n ppe deploy/ppegw; then
  chk "gateway: no credential -> 401" 401 "$HERE/call.sh" gateway --none
  chk "gateway: invalid key -> 401" 401 "$HERE/call.sh" gateway --invalid
  chk "gateway: gold key -> httpbin echo 200" 200 "$HERE/call.sh" gateway --alice
  chk "gateway: mock-model chat via router (alice)" 200 "$HERE/call.sh" gateway --alice --chat mockmodel
  chk "gateway: qwen2.5 chat via ollama-a, keyless (alice)" 200 "$HERE/call.sh" gateway --alice --chat qwen2.5 --max-tokens 4
  if ready providers ollama-b; then chk "gateway: ollama llama3.2 chat through the keyed proxy (alice)" 200 "$HERE/call.sh" gateway --alice --chat llama3.2; else echo "SKIP ollama chat (ollama-b not ready)"; fi
fi
exit $FAIL
