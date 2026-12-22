#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Management-path guards: API-key callers may not mint API keys (the custom
# 403), a model-carrying POST is denied at the llm: layer (Praxis's
# classification is path-blind, so the guard runs at BOTH layers), every
# non-canonical path spelling is denied, and the header-matcher trio
# (exact/regex/fallback) shows PPE 0.9.0's header-based route narrowing.
set -uo pipefail
source "$(dirname "$0")/_lib.sh"

FULL='{"model":"mockmodel","messages":[{"role":"user","content":"hi"}],"max_tokens":16}'

step "GET with an API key -> 403 with the custom body + x-ext-auth-reason (both management routes)"
gh="$(hdrs gateway --alice --path /maas-api/v1/api-keys)"
gcode="$(head -1 <<<"$gh" | awk '{print $2}')"
gbody="$(tr -d '\r' <<<"$gh" | awk 'NF {last=$0} END {print last}')"
greason="$(tr -d '\r' <<<"$gh" | grep -io '^x-ext-auth-reason: api-key-management' | head -1 || true)"
_check "exact path -> 403" 403 "$gcode"
_check "the custom body" '{"error":"api-key callers may not manage api keys"}' "$gbody"
_check "x-ext-auth-reason: api-key-management" "x-ext-auth-reason: api-key-management" "$(tr '[:upper:]' '[:lower:]' <<<"$greason")"
sh_="$(hdrs gateway --alice --path /maas-api/v1/api-keys/key-0001)"
scode="$(head -1 <<<"$sh_" | awk '{print $2}')"
sbody="$(tr -d '\r' <<<"$sh_" | awk 'NF {last=$0} END {print last}')"
_check "subpath -> 403" 403 "$scode"
_check "the custom body on the subpath route" '{"error":"api-key callers may not manage api keys"}' "$sbody"

step "A model-carrying POST is denied at the llm: layer (plain envelope, never the custom body)"
h1="$(hdrs gateway --alice --path /maas-api/v1/api-keys --method POST --data '{"model":"llama3.2"}' -- -H 'Content-Type: application/json')"
c1="$(head -1 <<<"$h1" | awk '{print $2}')"
v1="$(tr -d '\r' <<<"$h1" | grep -io '^x-policy-violation: .*' | head -1 || true)"
_check "minimal body -> 403 (the max_tokens cap denies one step before the guard)" 403 "$c1"
h2="$(hdrs gateway --alice --path /maas-api/v1/api-keys --method POST --data "$FULL" -- -H 'Content-Type: application/json')"
c2="$(head -1 <<<"$h2" | awk '{print $2}')"
v2="$(tr -d '\r' <<<"$h2" | grep -io '^x-policy-violation: cel' | head -1 || true)"
b2="$(tr -d '\r' <<<"$h2" | awk 'NF {last=$0} END {print last}')"
_check "full chat body -> 403 with X-Policy-Violation: cel (the management guard itself)" "X-Policy-Violation: cel" "$v2"
grep -q '"code":"cel"' <<<"$b2" && gotcel=yes || gotcel=no
_check "the cel code in the plain envelope" yes "$gotcel"
grep -q 'api-key callers may not manage' <<<"$b2" && gotcustom=yes || gotcustom=no
_check "never the custom body at the llm: layer" no "$gotcustom"

step "A bodyless POST is preempted at classification (documented, fail-closed)"
h3="$(hdrs gateway --alice --path /maas-api/v1/api-keys --method POST)"
c3="$(head -1 <<<"$h3" | awk '{print $2}')"
b3="$(tr -d '\r' <<<"$h3" | awk 'NF {last=$0} END {print last}')"
_check "bodyless POST -> 403" 403 "$c3"
grep -q 'llm.model_missing' <<<"$b3" && gotmm=yes || gotmm=no
_check "the llm.model_missing code (the preemption)" yes "$gotmm"

step "All non-canonical spellings denied at BOTH layers, never the echo"
allok=yes
for spelling in '/maas-api/v1/%61pi-keys' '/maas-api//v1/api-keys' '/maas-api/v1/./api-keys' \
                '/maas-api/v1/api-keys;x' '/maas-api/v1/api-keys?x' \
                '/maas-api/v1/%61pi-keys/key-0001' '/maas-api//v1/api-keys/key-0001' \
                '/maas-api/v1/./api-keys/key-0001' '/maas-api/v1/api-keys/key-0001;x' \
                '/maas-api/v1/api-keys/key-0001?x'; do
  g="$(QUIET=1 "$DEMO_DIR/tools/call.sh" gateway --alice --path "$spelling" -- --path-as-is 2>/dev/null | tail -1 || true)"
  p="$(QUIET=1 "$DEMO_DIR/tools/call.sh" gateway --frank --path "$spelling" --method POST --data "$FULL" \
       -- -H 'Content-Type: application/json' --path-as-is 2>/dev/null | tail -1 || true)"
  if [ "$g" = 403 ] && [ "$p" = 403 ]; then
    NOTE "$spelling: GET $g, model-carrying POST $p — denied, never the echo"
  else
    allok=no; NOTE "$spelling: GET $g, POST $p — expected both 403"
  fi
done
_check "all ten spellings 403 at both layers" yes "$allok"

step "The header-matcher trio (exact / regex / at-least-as-strict fallback)"
x_exact="$(code gateway --alice --path /maas-api/header-match -- -H 'x-demo-channel: partner')"
x_case="$(code gateway --alice --path /maas-api/header-match -- -H 'x-demo-channel: Partner')"
x_regex="$(code gateway --alice --path /maas-api/header-match -- -H 'x-demo-channel: internal')"
x_absent="$(code gateway --alice --path /maas-api/header-match)"
x_rep="$(code gateway --alice --path /maas-api/header-match -- -H 'x-demo-channel: partner' -H 'x-demo-channel: partner')"
b_case="$(rawout gateway --alice --path /maas-api/header-match -- -H 'x-demo-channel: Partner' | tail -n +2 | head -1)"
b_regex="$(rawout gateway --alice --path /maas-api/header-match -- -H 'x-demo-channel: internal' | tail -n +2 | head -1)"
b_absent="$(rawout gateway --alice --path /maas-api/header-match | tail -n +2 | head -1)"
b_rep="$(rawout gateway --alice --path /maas-api/header-match -- -H 'x-demo-channel: partner' -H 'x-demo-channel: partner' | tail -n +2 | head -1)"
_check "exact 'partner' -> 200 (the echo answers)" 200 "$x_exact"
_check "case-variant 'Partner' -> 403 (exact values compare case-sensitively)" 403 "$x_case"
_check "regex 'internal' -> 403 (its own naming deny)" 403 "$x_regex"
_check "absent header -> 403 (the fallback)" 403 "$x_absent"
_check "repeated 'partner, partner' -> 403 (joins with ', ', matches neither)" 403 "$x_rep"
grep -q 'regex-narrowed' <<<"$b_regex" && gotrx=yes || gotrx=no
_check "the regex route's body names itself" yes "$gotrx"
grep -q 'no channel matched' <<<"$b_case$b_absent$b_rep" && gotfb=yes || gotfb=no
_check "the fallback's body names itself" yes "$gotfb"

finish
