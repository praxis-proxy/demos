#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# API-key authentication: the gold key authenticates, the PPE projects the
# validated identity toward the backend (X-MaaS-*), a bad key denies without
# fallback, the health route bypasses auth, client-supplied X-MaaS-* headers
# are rejected, and the directory callout is cached.
set -uo pipefail
source "$(dirname "$0")/_lib.sh"

step "A valid gold key -> 200 with the identity projection on the echo"
out=$(rawout gateway --alice)
c="$(head -1 <<<"$out" | awk '{print $2}')"
u="$(tail -n +2 <<<"$out" | jqr '.headers["X-Maas-Username"] // "ABSENT"')"
g="$(tail -n +2 <<<"$out" | jqr '.headers["X-Maas-Group"] // "ABSENT"')"
s="$(tail -n +2 <<<"$out" | jqr '.headers["X-Maas-Subscription"] // "ABSENT"')"
_check "HTTP 200" 200 "$c"
_check "X-Maas-Username: alice" alice "$u"
_check "X-Maas-Group: sorted JSON array" '["maas-gold","system:authenticated"]' "$g"
_check "X-Maas-Subscription: SUBID1" SUBID1 "$s"

step "No credentials -> 401; the health route bypasses auth -> 200"
_check "no credential -> 401" 401 "$(code gateway --none)"
_check "health without credentials -> 200" 200 "$(code gateway --none --path /maas-api/health)"

step "A revoked key -> 401 (auth.key_unknown), one fresh directory callout, no fallback"
# the negative cache (10 s) may be warm from an earlier run — wait past it so
# the deny provably comes with a fresh callout
reset_maas_counters
NOTE "(waiting 11s past the api-key negative-cache TTL)"
sleep 11
h="$(hdrs gateway --revoked)"
c="$(head -1 <<<"$h" | awk '{print $2}')"
viol="$(tr -d '\r' <<<"$h" | grep -io '^x-policy-violation: auth.key_unknown' | head -1 || true)"
hits="$(validate_hits)"
_check "revoked key -> 401" 401 "$c"
_check "X-Policy-Violation: auth.key_unknown" "X-Policy-Violation: auth.key_unknown" "$viol"
_check "exactly one directory callout (the bearer branch was the only resolver run)" 1 "$hits"

step "Client-supplied X-MaaS-* headers never reach the echo"
_check "spoofed X-MaaS-Username on whoami -> 403 (CEL deny)" 403 "$(code gateway --alice -- -H 'X-MaaS-Username: root')"
# on the health route (no CEL deny) the client value is REMOVED and nothing is
# injected — removal happens before injection
out="$(rawout gateway --none --path /maas-api/health -- -H 'X-MaaS-Username: root')"
u="$(tail -n +2 <<<"$out" | jqr '.headers["X-Maas-Username"] // "ABSENT"')"
c="$(head -1 <<<"$out" | awk '{print $2}')"
_check "health echo answers 200" 200 "$c"
_check "health echo has NO X-Maas-Username (removed; nothing injected)" ABSENT "$u"

step "Validation cache: two identical calls within the TTL -> ONE directory callout"
attempt=0
while [ "$attempt" -lt 2 ]; do
  reset_maas_counters
  c1="$(code gateway --alice)"; c2="$(code gateway --alice)"
  hits="$(validate_hits)"
  { [ "$c1$c2" = 200200 ] && [ "$hits" = 1 ]; } && break
  attempt=$((attempt+1))
  [ "$attempt" -lt 2 ] && { NOTE "(the positive cache was warm from an earlier run; waiting 61s and retrying)"; sleep 61; }
done
_check "both calls 200" "200 200" "$c1 $c2"
_check "validate hit delta exactly 1 (the second call was served from cache)" 1 "$hits"
NOTE "the select callout is cached the same way (60 s, keyed on caller/subscription/model)"

finish
