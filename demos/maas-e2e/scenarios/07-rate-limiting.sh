#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Rate limiting, both in-process limiters: request counts (per model route,
# per (subscription, subject)) and TOKEN budgets (compound per
# (subscription, user), the reference TRLP tier numbers, admission at
# llm_input + settlement at llm_output, 429 + Retry-After + the
# X-RateLimit-* trio). Also the reset-on-restart semantics, the
# missing_usage_charge fallback, the SSE-never-settles gap, and the
# /v1/models exclusion. Slow by design: several 60s windows must expire
# (expect ~10 min).
set -uo pipefail
source "$(dirname "$0")/_lib.sh"

# per-counter mark arrays (bash 3.2: indexed, printed through guards)
declare -a TS_QWEN=() TS_MM=()
mark_qwen() { TS_QWEN+=( "$(date +%s)" ); }
mark_mm()   { TS_MM+=( "$(date +%s)" ); }
qwen_ts() { [ ${#TS_QWEN[@]} -gt 0 ] && printf '%s\n' "${TS_QWEN[@]}"; return 0; }
mm_ts()   { [ ${#TS_MM[@]} -gt 0 ]   && printf '%s\n' "${TS_MM[@]}"; return 0; }

step "Fresh counters: tick every counter once, then wait the window out"
NOTE "(one call per counter marks its window; waiting 61s from the newest empties them all)"
for args in "--carol --chat qwen2.5" "--dan --chat qwen2.5" "--alice --chat qwen2.5" "--eve --chat qwen2.5" \
            "--carol --chat mockmodel" "--dan --chat mockmodel" "--bob --chat mockmodel"; do
  code gateway $args >/dev/null 2>&1 || true
done
mark_qwen; mark_mm
wait_past 61 "$(now_ts)"

step "Request-count exhaustion: silver qwen2.5 -> 200 200 200 then a 429 with the header trio"
lseq=""
for i in 1 2 3 4; do c="$(code gateway --carol --chat qwen2.5 --max-tokens 8)"; lseq="$lseq $c"; done
lh="$(hdrs gateway --carol --chat qwen2.5 --max-tokens 8)"   # 5th call: a stable 429, one capture
l5="$(head -1 <<<"$lh" | awk '{print $2}')"
lra="$(tr -d '\r' <<<"$lh" | grep -io '^retry-after: [0-9]*' | head -1 || true)"
lrl="$(tr -d '\r' <<<"$lh" | grep -io '^x-ratelimit-limit: [^ ]*' | head -1 || true)"
lrr="$(tr -d '\r' <<<"$lh" | grep -io '^x-ratelimit-remaining: 0' | head -1 || true)"
lreset="$(tr -d '\r' <<<"$lh" | grep -io '^x-ratelimit-reset: [0-9]*' | head -1 || true)"
mark_qwen
_check "the sequence" " 200 200 200 429" "$lseq"
_check "the follow-up is a stable 429" 429 "$l5"
_check "X-RateLimit-Limit: 3 (the request counter)" yes "$(printf '%s' "$lrl" | grep -qi '^x-ratelimit-limit: 3' && echo yes || echo no)"
_check "Retry-After present (the window remainder)" yes "$([ -n "$lra" ] && echo yes || echo no)"
_check "X-RateLimit-Remaining: 0" yes "$([ -n "$lrr" ] && echo yes || echo no)"
_check "X-RateLimit-Reset present" yes "$([ -n "$lreset" ] && echo yes || echo no)"

wait_past 61 $(qwen_ts)

step "Independent request counters: interleaved carol/dan on qwen2.5"
aseq=""
for pair in c d c d c d; do
  case $pair in
    c) c="$(code gateway --carol --chat qwen2.5 --max-tokens 8)";;
    d) c="$(code gateway --dan --chat qwen2.5 --max-tokens 8)";;
  esac
  aseq="$aseq $pair=$c"
done
c4="$(code gateway --carol --chat qwen2.5 --max-tokens 8)"
d4="$(code gateway --dan --chat qwen2.5 --max-tokens 8)"
mark_qwen
_check "the interleaved six calls all 200" " c=200 d=200 c=200 d=200 c=200 d=200" "$aseq"
_check "carol's 4th -> 429 (her own counter)" 429 "$c4"
_check "dan's 4th -> 429 (independent of carol's)" 429 "$d4"

step "Gold exhausts at 10; the free tier is unmetered after 15"
gseq=()
for i in $(seq 1 11); do gseq+=( "$(code gateway --alice --chat qwen2.5 --max-tokens 8)" ); done
gok=yes
for i in 0 1 2 3 4 5 6 7 8 9; do [ "${gseq[$i]}" = 200 ] || gok=no; done
[ "${gseq[10]}" = 429 ] || gok=no
NOTE "gold x11: ${gseq[*]}"
_check "gold: the first ten 200, the 11th 429" yes "$gok"
fbad=0
for i in $(seq 1 15); do c="$(code gateway --eve --chat qwen2.5 --max-tokens 8)"; [ "$c" = 200 ] || fbad=$((fbad+1)); done
_check "free: 15 rapid requests, zero non-200 (no rule matches SUBID3)" 0 "$fbad"
mark_qwen

step "Per-model independence: carol's qwen window is spent; her mockmodel namespaces are fresh"
d1="$(code gateway --carol --chat mockmodel)"
mark_mm
_check "carol's mockmodel call right after her qwen 429 -> 200" 200 "$d1"

wait_past 61 $(mm_ts)

step "Token-budget exhaustion: silver mockmodel -> 200, 200, then the token 429"
s1="$(code gateway --carol --chat mockmodel)"
s2="$(code gateway --carol --chat mockmodel)"
h="$(hdrs gateway --carol --chat mockmodel)"      # the 3rd: ONE capture for code + headers
code_="$(head -1 <<<"$h" | awk '{print $2}')"
body="$(tr -d '\r' <<<"$h" | awk 'NF {last=$0} END {print last}')"
rlimit="$(tr -d '\r' <<<"$h" | grep -io '^x-ratelimit-limit: 1000[^ ]*' | head -1 || true)"
ra="$(tr -d '\r' <<<"$h" | grep -io '^retry-after: [0-9]*' | head -1 || true)"
rem="$(tr -d '\r' <<<"$h" | grep -io '^x-ratelimit-remaining: 0' | head -1 || true)"
reset_="$(tr -d '\r' <<<"$h" | grep -io '^x-ratelimit-reset: [0-9]*' | head -1 || true)"
mark_mm
_check "call 1 -> 200 (settles 600)" 200 "$s1"
_check "call 2 -> 200 (settles 1200)" 200 "$s2"
_check "call 3 -> 429 (the admission probe saw 1200 committed)" 429 "$code_"
grep -q 'ratelimit.exceeded' <<<"$body" && gotrl=yes || gotrl=no
_check "the ratelimit.exceeded code" yes "$gotrl"
_check "X-RateLimit-Limit: 1000 (the TOKEN limiter — the request one would say 3)" yes "$(printf '%s' "$rlimit" | grep -qi '^x-ratelimit-limit: 1000' && echo yes || echo no)"
_check "Retry-After present" yes "$([ -n "$ra" ] && echo yes || echo no)"
_check "X-RateLimit-Remaining: 0" yes "$([ -n "$rem" ] && echo yes || echo no)"
_check "X-RateLimit-Reset present" yes "$([ -n "$reset_" ] && echo yes || echo no)"

step "The compound (subscription, user) key: dan's token window is his own"
c3="$(code gateway --dan --chat mockmodel)"
mark_mm
_check "dan's mockmodel call passes while carol's window is spent" 200 "$c3"
NOTE "a per-subscription key would have refused dan too — the [subscription, user] key is the reference TRLP's counters shape"

step "Gold's both windows enforce together (10k/min AND 500k/day in one header)"
b1="$(code gateway --bob --chat mockmodel -- -H 'X-Mock-Usage-Total: 12000')"
h="$(hdrs gateway --bob --chat mockmodel -- -H 'X-Mock-Usage-Total: 12000')"
code_="$(head -1 <<<"$h" | awk '{print $2}')"
rlimit="$(tr -d '\r' <<<"$h" | grep -io '^x-ratelimit-limit: .*' | head -1 || true)"
ra="$(tr -d '\r' <<<"$h" | grep -io '^retry-after: [0-9]*' | head -1 || true)"
rem="$(tr -d '\r' <<<"$h" | grep -io '^x-ratelimit-remaining: 0' | head -1 || true)"
mark_mm
_check "one 12000-token settle -> 200 (the minute window is 10000; the admission probe still passes)" 200 "$b1"
_check "the next admission -> 429" 429 "$code_"
_check "X-RateLimit-Limit carries BOTH windows" yes "$(printf '%s' "$rlimit" | grep -q '10000;w=60' && printf '%s' "$rlimit" | grep -q '500000;w=86400' && echo yes || echo no)"
_check "Retry-After present" yes "$([ -n "$ra" ] && echo yes || echo no)"
_check "X-RateLimit-Remaining: 0" yes "$([ -n "$rem" ] && echo yes || echo no)"

wait_past 61 $(mm_ts)

step "In-process counters reset on restart (the honest persistence semantics)"
e1="$(code gateway --carol --chat mockmodel -- -H 'X-Mock-Usage-Total: 1000')"   # settles 1000
pre="$(code gateway --carol --chat mockmodel)"                                    # 1000+1 > 1000 -> 429
before="$(pod_start_time)"
$K -n ppe rollout restart deploy/ppegw >/dev/null 2>&1
$K -n ppe rollout status deploy/ppegw --timeout=180s >/dev/null 2>&1 || { NOTE "rollout did not finish"; }
after="$(pod_start_time)"
ready=no
for i in $(seq 1 30); do
  case "$(code gateway --none)" in 401|200|403) ready=yes; break;; esac
  sleep 2
done
post="$(code gateway --carol --chat mockmodel)"
mark_mm
_check "exhaustion setup: the 1000-override -> 200" 200 "$e1"
_check "the next call in the same window -> 429" 429 "$pre"
_check "the pod restarted (start time changed)" yes "$([ -n "$before" ] && [ "$before" != "$after" ] && echo yes || echo no)"
_check "the listener came back" yes "$ready"
_check "the same window after the restart -> 200 (the in-process counters reset)" 200 "$post"

wait_past 61 $(mm_ts)

step "The missing_usage_charge fallback, both faces"
d1="$(code gateway --dan --chat mockmodel -- -H 'X-Mock-Usage-Total: 0')"   # 0 is UNSET -> settles 600
d2="$(code gateway --dan --chat mockmodel)"
d3h="$(hdrs gateway --dan --chat mockmodel)"
d3="$(head -1 <<<"$d3h" | awk '{print $2}')"
d3limit="$(tr -d '\r' <<<"$d3h" | grep -io '^x-ratelimit-limit: 1000[^ ]*' | head -1 || true)"
mark_mm
_check "(a) the 0-override -> 200 (the mock treats 0 as unset; 600 settled)" 200 "$d1"
_check "(a) the 2nd -> 200 (1200 committed)" 200 "$d2"
_check "(a) the 3rd -> the token 429" 429 "$d3"
_check "(a) the limit header says 1000 (three 600 settles, not the 8192 fallback)" yes "$(printf '%s' "$d3limit" | grep -qi '^x-ratelimit-limit: 1000' && echo yes || echo no)"

wait_past 61 $(mm_ts)

c1="$(code gateway --carol --chat mockmodel -- -H 'X-Mock-Usage-Total: -1')"   # invalid usage -> settles 8192
c2h="$(hdrs gateway --carol --chat mockmodel)"
c2="$(head -1 <<<"$c2h" | awk '{print $2}')"
mark_mm
_check "(b) the invalid -1 usage -> 200 (the fallback charged 8192)" 200 "$c1"
_check "(b) the next call -> 429 (8192+1 > 1000 — the window exhausted in ONE settle)" 429 "$c2"

wait_past 61 $(mm_ts)

step "SSE streams never settle (the unmetered-streams gap, asserted)"
c1="$(code gateway --carol --chat mockmodel -- -H 'X-Mock-Usage-Total: 500')"   # settles 500
c2="$(code gateway --carol --chat mockmodel --stream)"                            # SSE: settles NOTHING
c3="$(code gateway --carol --chat mockmodel)"                                    # 501 <= 1000 -> 200: the proof
c4="$(code gateway --carol --chat mockmodel)"                                    # over budget -> 429
mark_mm
_check "the 500-settle -> 200" 200 "$c1"
_check "the streamed call -> 200 (passed through, uncharged)" 200 "$c2"
_check "the plain call after the stream -> 200 (the stream contributed NOTHING — a settled stream would have refused this)" 200 "$c3"
_check "the next call -> 429" 429 "$c4"

step "The /v1/models exclusion: fifteen rapid GETs, never limited"
bad=0
for i in $(seq 1 15); do c="$(code gateway --carol --path /v1/models)"; [ "$c" = 200 ] || bad=$((bad+1)); done
_check "15 rapid /v1/models GETs with the silver key -> all 200 (limiters run only on llm: routes)" 0 "$bad"

finish
