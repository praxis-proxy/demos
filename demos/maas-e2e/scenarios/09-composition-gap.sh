#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# The composition gap, live on the PPE side: a Keycloak JWT sent the
# real-world way — `Authorization: Bearer eyJ…` beside cluster tokens on one
# route — cannot be expressed by the conditional group (no condition can
# split the same-shape Bearer populations; first_applicable has no fallback;
# identity/jwt denies where the lookup resolvers decline). TokenReview
# rejects the Keycloak token and its verdict is FINAL. The demo composes via
# the X-Oidc-Token header convention instead; a Kuadrant/Authorino
# deployment answers 200 on the same request through fall-through — the
# head-to-head is DESCRIBED in docs/kuadrant.md (not deployed here).
set -uo pipefail
source "$(dirname "$0")/_lib.sh"

KC="$("$DEMO_DIR/tools/token.sh" kc --user carol)" || { echo "Keycloak unreachable — this scenario needs it (build the env without SKIP_KEYCLOAK)" >&2; exit 2; }
SA="$("$DEMO_DIR/tools/token.sh" sa)"

step "The convention works: the same token as the BARE X-Oidc-Token header -> 200"
out="$(rawout gateway --kc carol)"
c="$(head -1 <<<"$out" | awk '{print $2}')"
u="$(tail -n +2 <<<"$out" | jqr '.headers["X-Maas-Username"] // "ABSENT"')"
_check "bare header -> 200" 200 "$c"
_check "X-Maas-Username: carol" carol "$u"

step "The real-world spelling -> the kube branch, TokenReview rejects it, FINAL"
h="$(hdrs gateway --kc-bearer carol)"
gp="$(head -1 <<<"$h" | awk '{print $2}')"
gv="$(tr -d '\r' <<<"$h" | grep -io '^x-policy-violation: auth.token_unauthenticated' | head -1 || true)"
_check "Bearer-Keycloak on Authorization -> 401 (no fallback from the selected branch)" 401 "$gp"
_check "X-Policy-Violation: auth.token_unauthenticated (TokenReview's verdict)" "X-Policy-Violation: auth.token_unauthenticated" "$gv"
NOTE "the conditions cannot distinguish this Bearer eyJ… from a cluster token's Bearer eyJ… — that is the gap"

step "The contrast that frames it: a cluster token on the same route -> 200"
c="$(code gateway --bearer "$SA")"
_check "the SA bearer still authenticates on the same route" 200 "$c"

step "Both populations, one route — what works and what does not"
printf '  %-58s %s\n' "X-Oidc-Token: <keycloak jwt> (the convention)" "200 — the oidc branch"
printf '  %-58s %s\n' "Authorization: Bearer <sa token>" "200 — the kube branch"
printf '  %-58s %s\n' "Authorization: Bearer <keycloak jwt>" "401 — INEXPRESSIBLE (the gap)"
NOTE "see docs/kuadrant.md: a Kuadrant/Authorino deployment composes all three through fall-through (200 on the"
NOTE "Bearer-Keycloak row), the reference AuthPolicy's own warning about the ordering, and praxis-proxy/policy#484 —"
NOTE "the open upstream fix (an issuer-aware condition attribute) that would dissolve the convention."

finish
