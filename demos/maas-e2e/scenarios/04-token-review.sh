#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Kubernetes TokenReview: an SA token authenticates on the same routes as API
# keys (the group's kube branch), the wrong audience denies, and a
# TokenReview identity — which carries no subscription claim — can mint API
# keys by GET but never completes a chat call (fail-closed at the limiter's
# binding).
set -uo pipefail
source "$(dirname "$0")/_lib.sh"

SA="$("$DEMO_DIR/tools/token.sh" sa)"
BAD="$("$DEMO_DIR/tools/token.sh" sa other-sa --aud wrong)"

step "A valid SA token -> 200 with the TokenReview identity, no subscription header"
out="$(rawout gateway --bearer "$SA")"
c="$(head -1 <<<"$out" | awk '{print $2}')"
u="$(tail -n +2 <<<"$out" | jqr '.headers["X-Maas-Username"] // "ABSENT"')"
s="$(tail -n +2 <<<"$out" | jqr '.headers["X-Maas-Subscription"] // "ABSENT"')"
_check "SA token -> 200" 200 "$c"
_check "X-Maas-Username: the SA identity" "system:serviceaccount:maas-demo:demo-sa" "$u"
_check "no X-Maas-Subscription (omitted — TokenReview carries no subscription claim)" ABSENT "$s"

step "The wrong-audience control -> 401"
h="$(hdrs gateway --bearer "$BAD")"
c="$(head -1 <<<"$h" | awk '{print $2}')"
viol="$(tr -d '\r' <<<"$h" | grep -io '^x-policy-violation: auth.token_unauthenticated' | head -1 || true)"
_check "wrong-audience SA token -> 401" 401 "$c"
_check "X-Policy-Violation: auth.token_unauthenticated" "X-Policy-Violation: auth.token_unauthenticated" "$viol"

step "Mint by GET: a TokenReview caller passes through on the management path"
out="$(rawout gateway --bearer "$SA" --path /maas-api/v1/api-keys)"
c="$(head -1 <<<"$out" | awk '{print $2}')"
u="$(tail -n +2 <<<"$out" | jqr '.headers["X-Maas-Username"] // "ABSENT"')"
s="$(tail -n +2 <<<"$out" | jqr '.headers["X-Maas-Subscription"] // "ABSENT"')"
a="$(tail -n +2 <<<"$out" | jqr '.headers["Authorization"] // "ABSENT"')"
_check "GET /maas-api/v1/api-keys with an SA token -> 200 (the echo answers)" 200 "$c"
_check "the echo shows the SA identity" "system:serviceaccount:maas-demo:demo-sa" "$u"
_check "no X-Maas-Subscription" ABSENT "$s"
grep -q 'Bearer ey' <<<"$a" && gotf=yes || gotf=no
_check "the caller's Authorization is forwarded (recorded Authorino-parity posture)" yes "$gotf"

step "A POST never gets through, whatever the identity (fail-closed both ways)"
sp="$(code gateway --bearer "$SA" --path /maas-api/v1/api-keys --method POST)"
spbody="$(rawout gateway --bearer "$SA" --path /maas-api/v1/api-keys --method POST | tail -n +2 | head -1)"
mp="$(code gateway --bearer "$SA" --path /maas-api/v1/api-keys --method POST \
  --data '{"model":"mockmodel","messages":[{"role":"user","content":"hi"}],"max_tokens":16}' -- -H 'Content-Type: application/json')"
mpbody="$(rawout gateway --bearer "$SA" --path /maas-api/v1/api-keys --method POST \
  --data '{"model":"mockmodel","messages":[{"role":"user","content":"hi"}],"max_tokens":16}' -- -H 'Content-Type: application/json' | tail -n +2 | head -1)"
_check "bodyless POST -> 403 llm.model_missing (preempted at classification)" 403 "$sp"
grep -q 'llm.model_missing' <<<"$spbody" && gotmm=yes || gotmm=no
_check "the model_missing code in the body" yes "$gotmm"
_check "model-carrying POST -> 400 ratelimit.missing_attribute (the limiter's binding, before policy)" 400 "$mp"
grep -q 'ratelimit.missing_attribute' <<<"$mpbody" && gotma=yes || gotma=no
_check "the missing_attribute code in the body" yes "$gotma"

step "The metered-route caveat: an SA chat call denies at the same binding"
h="$(hdrs gateway --bearer "$SA" --chat mockmodel)"
c="$(head -1 <<<"$h" | awk '{print $2}')"
viol="$(tr -d '\r' <<<"$h" | grep -io '^x-policy-violation: ratelimit.missing_attribute' | head -1 || true)"
_check "SA token on mockmodel -> 400 ratelimit.missing_attribute (no subscription claim for the binding)" 400 "$c"
_check "X-Policy-Violation: ratelimit.missing_attribute" "X-Policy-Violation: ratelimit.missing_attribute" "$viol"

finish
