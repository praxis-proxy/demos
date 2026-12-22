#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Routed provider credentials, live on real inference: the publisher's
# routing decision selects the credential reference, the policy fetches the
# caller's subscription, narrows the allowed keys, strips the caller's
# credentials and binds the ONE entitlement-selected key — the keyed-ollama
# proxy in front of ollama-b genuinely enforces it (401 without it) and
# fingerprints what arrived. The three-way contrast: bound (llama3.2),
# stripped-empty (mockmodel), untouched (qwen2.5); the free tier is refused
# on the credentialed route. The TAGGED spellings (llama3.2:1b via the keyed
# proxy, qwen2.5:0.5b via ollama-a) resolve to the same routes and the same
# entitlement-selected keys — a :tag is spelling, not identity.
set -uo pipefail
source "$(dirname "$0")/_lib.sh"

step "Warm-up: carol's llama request window is known-fresh"
c0="$(code gateway --carol --chat llama3.2 --max-tokens 16)"
if [ "$c0" = 429 ]; then
  NOTE "(carol's request window was warm from an earlier run)"
fi
# Wait out the window after warm-up REGARDLESS of its outcome: even a 200
# warm-up spends one of carol's 3/min ticks, and the status+completion pair
# below must land in a fresh window (deterministic after any earlier run).
wait_past 61 "$(now_ts)"

step "THE HEADLINE: carol's llama3.2 chat runs REAL inference through the keyed proxy with the bound key"
dflt="$(provider_key llama_default)"; fdef="$(key_fp "$dflt")"
prem="$(provider_key llama_premium)"; fprem="$(key_fp "$prem")"
reset_keyed_debug
ccode="$(code gateway --carol --chat llama3.2 --max-tokens 16)"
completion="$(rawout gateway --carol --chat llama3.2 --max-tokens 16 | tail -n +2 | jqr '.choices[0].message.content // "ABSENT"')"
last="$(keyed_last)"
auth_ok="$(jqr '.auth_ok // "ABSENT"' <<<"$last")"
via="$(jqr '.accepted_via // "ABSENT"' <<<"$last")"
xfp="$(jqr '.credential_headers["x-api-key"].fingerprint // "ABSENT"' <<<"$last")"
xauth="$(jqr '.credential_headers.authorization.present // false' <<<"$last")"
_check "carol's llama3.2 chat -> 200" 200 "$ccode"
_check "a REAL completion came back (ollama-b answered)" yes "$([ -n "$completion" ] && [ "$completion" != ABSENT ] && echo yes || echo no)"
_check "the proxy accepted the request (auth_ok)" true "$auth_ok"
_check "the key arrived as x-api-key" x-api-key "$via"
_check "the x-api-key fingerprint is the bound llama_default value" "$fdef" "$xfp"
_check "ZERO caller credentials reached the provider (no Authorization)" false "$xauth"

step "The entitlement selects the key: alice (gold) binds llama_premium on the SAME route"
acode="$(code gateway --alice --chat llama3.2 --max-tokens 16)"
last2="$(keyed_last)"
fp2="$(jqr '.credential_headers["x-api-key"].fingerprint // "ABSENT"' <<<"$last2")"
auth2="$(jqr '.credential_headers.authorization.present // false' <<<"$last2")"
_check "alice's llama3.2 chat -> 200" 200 "$acode"
_check "her bind carries the llama_premium fingerprint (same route, same reference, different key)" "$fprem" "$fp2"
_check "zero caller credentials again" false "$auth2"
gtag="$(code gateway --gold --chat "llama3.2:1b" --max-tokens 16)"
fpg="$(keyed_last | jqr '.credential_headers["x-api-key"].fingerprint // "ABSENT"')"
_check "the TAGGED spelling llama3.2:1b -> 200 on the same credentialed route" 200 "$gtag"
_check "its bind carries the same llama_premium key (the :tag is spelling, not identity)" "$fprem" "$fpg"

step "The proxy genuinely enforces: a wrong key direct on the proxy -> 401"
# Direct on the SANCTIONED path: the localhost port-forward (node-originated,
# exempt from the ingress policy). The toolbox is correctly BLOCKED by
# keyed-ollama-gateway-only — PPE is the sole pod-network path to the proxy —
# so the enforcement probe rides the same forward the debug reads use.
keyed_forward >/dev/null 2>&1 || true
wcode="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 \
  -X POST "http://localhost:$KEYED_PF_PORT/v1/chat/completions" \
  -H 'x-api-key: sk-bogus-key-000000000000000000000' -H 'Content-Type: application/json' \
  -d '{"model":"llama3.2","messages":[{"role":"user","content":"hi"}],"max_tokens":16}')"
_check "wrong key direct -> 401 (the enforcement is real)" 401 "$wcode"

step "The free tier is REFUSED on the credentialed route (narrowing leaves nothing)"
reset_keyed_debug
k0="$(keyed_count)"
ebody="$(rawout gateway --eve --chat llama3.2 --max-tokens 16)"
ecode="$(head -1 <<<"$ebody" | awk '{print $2}')"
viol="$(grep -io 'credential.reference_not_allowed' <<<"$ebody" | head -1 || true)"
k1="$(keyed_count)"
qcode="$(code gateway --eve --chat qwen2.5 --max-tokens 8)"
_check "eve on llama3.2 -> 403 credential.reference_not_allowed" 403 "$ecode"
_check "the denial code in the body" credential.reference_not_allowed "${viol:-<absent>}"
_check "NO provider was called (the proxy saw nothing new)" "$k0" "$k1"
_check "her keyless qwen2.5 path still works (the untouched contrast serves her)" 200 "$qcode"

step "The keyless opted-in route: mockmodel strips the caller and binds NOTHING"
reset_mm_debug
mcode="$(code gateway --carol --chat mockmodel)"
keys="$(mm_last | jqr '.credential_headers | length')"
_check "carol's mockmodel chat -> 200" 200 "$mcode"
_check "mock-model saw ZERO credential headers (stripped-empty)" 0 "$keys"

step "The untouched route: qwen2.5 (not opted in) forwards the caller's Authorization"
qcode="$(code gateway --eve --chat qwen2.5 --max-tokens 8)"
whoami_auth="$(rawout gateway --eve | tail -n +2 | jqr '.headers["Authorization"] // "ABSENT"')"
_check "eve's qwen2.5 chat -> 200" 200 "$qcode"
_check "the whoami echo keeps the caller's Authorization (opt-in semantics)" "Bearer sk-oai-free-eve" "$whoami_auth"
ctag="$(code gateway --carol --chat "qwen2.5:0.5b" --max-tokens 8)"
_check "carol's TAGGED qwen2.5:0.5b -> 200 via the same untouched route" 200 "$ctag"

step "The layering proof: a crafted X-Model on a stray path never reaches an inference upstream"
kcount0="$(keyed_count)"
s500="$(code gateway --alice --path /hello -- -H 'X-Model: llama3.2')"
sbody="$(rawout gateway --alice --path /hello -- -H 'X-Model: llama3.2' | tail -n +2 | head -1)"
s401="$(code gateway --none --path /hello -- -H 'X-Model: llama3.2')"
kcount1="$(keyed_count)"
_check "valid key + GET /hello + crafted X-Model -> the bare 500 (no cluster: model_to_header replaced the header)" 500 "$s500"
_check "with an EMPTY body" "" "${sbody:-}"
_check "unauthenticated -> the proper 401 (the PPE gate runs before routing)" 401 "$s401"
_check "the keyed proxy saw no new requests (never an inference upstream)" "$kcount0" "$kcount1"

finish
