#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Credential precedence: the first_applicable group picks ONE of the four
# methods per request and the chosen branch's verdict is FINAL — bearer API
# key over a valid x-api-key beside it, no fallback on a chosen-but-invalid
# key, TokenReview only for other bearers, and a hard 401 when no branch
# holds.
set -uo pipefail
source "$(dirname "$0")/_lib.sh"

step "A valid bearer key selects the bearer branch; TokenReview is never consulted"
n0="$(tr_snap n0)"
out="$(rawout gateway --alice)"
c="$(head -1 <<<"$out" | awk '{print $2}')"
u="$(tail -n +2 <<<"$out" | jqr '.headers["X-Maas-Username"] // "ABSENT"')"
x="$(code gateway --xkey sk-oai-gold-bob)"   # a second branch flow, same property
sleep 2; n1="$(tr_snap n1)"
_check "bearer key -> 200" 200 "$c"
_check "X-Maas-Username: alice" alice "$u"
_check "the header-branch flow also 200" 200 "$x"
_check "TokenReview callout log stays empty across both API-key requests" "$n0" "$n1"

step "Extraction parity: 'bearer   sk-oai-gold-alice' (lowercase scheme, extra spaces)"
n0="$(tr_snap n0)"
out="$(rawout gateway --none -- -H $'Authorization: bearer   sk-oai-gold-alice')"
c="$(head -1 <<<"$out" | awk '{print $2}')"
u="$(tail -n +2 <<<"$out" | jqr '.headers["X-Maas-Username"] // "ABSENT"')"
sleep 2; n1="$(tr_snap n1)"
_check "200 (the condition and the resolver share split_auth_scheme)" 200 "$c"
_check "X-Maas-Username: alice" alice "$u"
_check "never TokenReview" "$n0" "$n1"

step "x-api-key only selects the header branch"
out="$(rawout gateway --xkey sk-oai-gold-bob)"
c="$(head -1 <<<"$out" | awk '{print $2}')"
u="$(tail -n +2 <<<"$out" | jqr '.headers["X-Maas-Username"] // "ABSENT"')"
s="$(tail -n +2 <<<"$out" | jqr '.headers["X-Maas-Subscription"] // "ABSENT"')"
_check "x-api-key only -> 200" 200 "$c"
_check "X-Maas-Username: bob" bob "$u"
_check "X-Maas-Subscription: SUBID1" SUBID1 "$s"

step "Step order is the precedence: a bearer key beside a valid x-api-key resolves as the key caller"
out="$(rawout gateway --alice --xkey sk-oai-gold-bob)"
c="$(head -1 <<<"$out" | awk '{print $2}')"
u="$(tail -n +2 <<<"$out" | jqr '.headers["X-Maas-Username"] // "ABSENT"')"
_check "200 (the bearer branch won)" 200 "$c"
_check "X-Maas-Username: alice" alice "$u"

step "No fallback: a revoked bearer beside a VALID x-api-key still denies"
reset_maas_counters
NOTE "(waiting 11s past the api-key negative-cache TTL)"
sleep 11
n0="$(tr_snap n0)"
h="$(hdrs gateway --revoked --xkey sk-oai-gold-bob)"
c="$(head -1 <<<"$h" | awk '{print $2}')"
viol="$(tr -d '\r' <<<"$h" | grep -io '^x-policy-violation: auth.key_unknown' | head -1 || true)"
hits="$(validate_hits)"
sleep 2; n1="$(tr_snap n1)"
_check "401 (the chosen branch's verdict is final)" 401 "$c"
_check "X-Policy-Violation: auth.key_unknown" "X-Policy-Violation: auth.key_unknown" "$viol"
_check "validate hit delta exactly 1 (the header branch never ran)" 1 "$hits"
_check "TokenReview never ran either" "$n0" "$n1"

step "No branch holding -> 401 auth.unrecognized_credential naming the fills: slot"
h="$(hdrs gateway --none)"
c1="$(head -1 <<<"$h" | awk '{print $2}')"
v1="$(tr -d '\r' <<<"$h" | grep -io '^x-policy-violation: auth.unrecognized_credential' | head -1 || true)"
b1="$(rawout gateway --none | tail -n +2 | head -1)"
h="$(hdrs gateway --none -- -H 'Authorization: Basic dXNlcjpwYXNz')"
c2="$(head -1 <<<"$h" | awk '{print $2}')"
v2="$(tr -d '\r' <<<"$h" | grep -io '^x-policy-violation: auth.unrecognized_credential' | head -1 || true)"
b2="$(rawout gateway --none -- -H 'Authorization: Basic dXNlcjpwYXNz' | tail -n +2 | head -1)"
_check "no credential -> 401" 401 "$c1"
_check "violation code" "X-Policy-Violation: auth.unrecognized_credential" "$v1"
_check "Basic -> 401" 401 "$c2"
_check "violation code" "X-Policy-Violation: auth.unrecognized_credential" "$v2"
grep -q "nothing fills .subject." <<<"$b1" && got1=yes || got1=no
grep -q "nothing fills .subject." <<<"$b2" && got2=yes || got2=no
_check "the diagnostic names the fills: subject slot" yes "$got1"
_check "the Basic diagnostic names the slot too" yes "$got2"

finish
