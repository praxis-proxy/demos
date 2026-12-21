#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# The external-OIDC leg: a Keycloak JWT is accepted at the SAME routes as
# API keys and cluster tokens — the caller sends the BARE token in the
# synthetic X-Oidc-Token header (the demo's credential-location convention;
# see config/ppe.yaml's header for the rationale and the upstream fix it
# awaits). Covers the projection, the azp rule, the opts-in edge, the
# negative fixtures, and the metered-routes caveat.
set -uo pipefail
source "$(dirname "$0")/_lib.sh"

KC="$("$DEMO_DIR/tools/token.sh" kc --user carol)" || { echo "Keycloak unreachable — this scenario needs it (build the env without SKIP_KEYCLOAK)" >&2; exit 2; }
SA="$("$DEMO_DIR/tools/token.sh" sa)"

step "A valid JWT via the header -> 200 with the projection, beside a cluster token on the same route"
out="$(rawout gateway --oidc "$KC")"
c="$(head -1 <<<"$out" | awk '{print $2}')"
u="$(tail -n +2 <<<"$out" | jqr '.headers["X-Maas-Username"] // "ABSENT"')"
g="$(tail -n +2 <<<"$out" | jqr '.headers["X-Maas-Group"] // "ABSENT"')"
s="$(tail -n +2 <<<"$out" | jqr '.headers["X-Maas-Subscription"] // "ABSENT"')"
canary="$(code gateway --sa)"
_check "X-Oidc-Token (bare) -> 200" 200 "$c"
_check "X-Maas-Username: carol (preferred_username mapping)" carol "$u"
_check "X-Maas-Group: the realm groups claim" '["maas-silver"]' "$g"
_check "no X-Maas-Subscription (JWT callers carry no subscription claim)" ABSENT "$s"
_check "the SA canary on the SAME route -> 200 (both populations coexist)" 200 "$canary"

step "The azp rule, traced across the three caller classes"
# the deny-dual skips every caller without azp; the valid JWT's azp == maas-client
_check "JWT caller (azp == maas-client) -> 200" 200 "$(code gateway --oidc "$KC")"
_check "API-key caller (no azp) -> 200, rule skipped" 200 "$(code gateway --alice)"
_check "TokenReview caller (no azp) -> 200, rule skipped" 200 "$(code gateway --sa)"
WAT="$("$DEMO_DIR/tools/token.sh" kc --user carol --fixture wrong-audience 2>/dev/null)"
h="$(hdrs gateway --oidc "$WAT")"
wcode="$(head -1 <<<"$h" | awk '{print $2}')"
wviol="$(tr -d '\r' <<<"$h" | grep -io '^x-policy-violation: auth.audience_mismatch' | head -1 || true)"
NOTE "the wrong-azp 403 is not mintable in this realm (the fixture carries no aud); the wrong-audience negative asserts instead"
_check "wrong-audience fixture -> 401" 401 "$wcode"
_check "X-Policy-Violation: auth.audience_mismatch" "X-Policy-Violation: auth.audience_mismatch" "$wviol"

step "The opts-in edge: presenting the header opts into the JWT method — garbage denies FINAL"
_check "X-Oidc-Token: garbage alone -> 401" 401 "$(code gateway --oidc garbage)"
h="$(hdrs gateway --sa -- -H 'X-Oidc-Token: garbage')"
g3b="$(head -1 <<<"$h" | awk '{print $2}')"
g3v="$(tr -d '\r' <<<"$h" | grep -io '^x-policy-violation: auth.malformed_credential' | head -1 || true)"
_check "garbage BESIDE a valid SA bearer -> still 401 (no fallback to the kube branch)" 401 "$g3b"
_check "X-Policy-Violation: auth.malformed_credential" "X-Policy-Violation: auth.malformed_credential" "$g3v"

step "The metered caveat: a JWT caller on an llm: route hits the limiter's binding"
# tick carol's mockmodel token window so its expiry is known, then wait it out
c0="$(code gateway --carol --chat mockmodel)"
NOTE "(carol's mockmodel tick: $c0; waiting the window out so the caveat's 400 is unambiguous)"
wait_past 61 "$(now_ts)"
h="$(hdrs gateway --kc carol --chat mockmodel)"
mcode="$(head -1 <<<"$h" | awk '{print $2}')"
mviol="$(tr -d '\r' <<<"$h" | grep -io '^x-policy-violation: ratelimit.missing_attribute' | head -1 || true)"
NOTE "the JWT caller authenticated (the branch resolved), but carries no claim.subscription for the limiter's binding"
_check "JWT caller on mockmodel -> 400 ratelimit.missing_attribute" 400 "$mcode"
_check "X-Policy-Violation: ratelimit.missing_attribute" "X-Policy-Violation: ratelimit.missing_attribute" "$mviol"

step "Negative fixtures via the header (minted live from the realm)"
WI="$("$DEMO_DIR/tools/token.sh" kc --user carol --fixture wrong-issuer 2>/dev/null)"
BS="$("$DEMO_DIR/tools/token.sh" kc --user carol --fixture bad-signature 2>/dev/null)"
vi="$(hviol auth.untrusted_issuer gateway --oidc "$WI")"
vb="$(hviol auth.signature_invalid gateway --oidc "$BS")"
_check "wrong-issuer -> 401 auth.untrusted_issuer" "X-Policy-Violation: auth.untrusted_issuer" "$vi"
_check "bad-signature -> 401 auth.signature_invalid" "X-Policy-Violation: auth.signature_invalid" "$vb"
if [ "${SKIP_EXPIRED:-0}" != 1 ]; then
  NOTE "(the expired fixture sleeps 70 s against the 60 s jwt leeway; SKIP_EXPIRED=1 skips it)"
  EX="$(EXPIRE_WAIT=70 "$DEMO_DIR/tools/token.sh" kc --user carol --fixture expired 2>/dev/null)"
  ve="$(hviol auth.token_expired gateway --oidc "$EX")"
  _check "expired -> 401 auth.token_expired" "X-Policy-Violation: auth.token_expired" "$ve"
else
  NOTE "SKIP_EXPIRED=1: the expired fixture was skipped"
fi

finish
