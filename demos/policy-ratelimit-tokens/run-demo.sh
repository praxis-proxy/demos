#!/usr/bin/env bash
# End-to-end token rate-limit demo: build Praxis core from source, run it in front
# of a mock model, and verify the walkthrough with real agent tokens. Exits
# nonzero on any unexpected outcome.
#
# Topology:
#   * jwt-issuer + mock-model run in docker-compose (sidecars).
#   * Praxis runs on the HOST, built by ./build-praxis.sh.
#
# This is the DETERMINISTIC path: the model reports programmed token usage (the
# X-Mock-Total-Tokens request header) and the "agent" is this script.
#
# Requirements: docker (compose), cargo, python3, openssl, curl, jq.
#
# Usage:
#   ./run-demo.sh
set -euo pipefail
cd "$(dirname "$0")"

GW="http://127.0.0.1:8096"
MODEL="http://127.0.0.1:9101"
GATEWAY_LOG="gateway.log"
export RUST_LOG="${RUST_LOG:-info}"

step() { printf "\n\033[1;34m[tokens]\033[0m %s\n" "$*"; }
ok()   { printf "  \033[1;32m✓\033[0m %s\n" "$*"; }
info() { printf "  %s\n" "$*"; }
die()  { printf "  \033[1;31m✗ %s\033[0m\n" "$*" >&2; exit 1; }

fails=0
bad() { printf "  \033[1;31m✗ %s\033[0m\n" "$*" >&2; fails=$((fails + 1)); }

GW_PID=""
HDRS="$(mktemp)"; BODY="$(mktemp)"
cleanup() {
  [ -n "$GW_PID" ] && kill "$GW_PID" 2>/dev/null || true
  rm -f "$HDRS" "$BODY"
  docker compose down >/dev/null 2>&1 || true
}
trap cleanup EXIT

wait_port() {  # host port timeout
  local host="$1" port="$2" timeout="${3:-30}" i=0
  while ! (exec 3<>"/dev/tcp/${host}/${port}") 2>/dev/null; do
    i=$((i + 1)); [ "$i" -ge "$timeout" ] && return 1; sleep 1
  done
  exec 3>&- || true
  return 0
}

# The per-agent, per-model budget the policy sets (token-policy.yaml). The gateway
# does not expose its counters, so the demo derives each one: LEDGER is the running
# sum of the `usage.total_tokens` every admitted response reported, per agent and
# model. That is exactly what the limiter charges, so the sum is the counter.
MAX_PER_AGENT=90
# The budget all agents share on `small` (token-policy.yaml).
SHARED_SMALL=150
# Charged when a completion reports no usage, or zero (token-policy.yaml).
MISSING_CHARGE=40
declare -A LEDGER
# Rate-limit headers seen on admitted (200) responses. A limiter speaks only when
# it denies, so this must stay 0.
RL_ON_ADMITTED=0

# chat <agent|none> <model> <tokens|none> [status]
# One chat completion through the gateway as <agent> (blue, green, nosub, or none
# for no credential). The model fixture reports exactly <tokens> total tokens, or
# no usage with `none`, or fails with [status]. Sets $STATUS to the HTTP status
# code and keeps the response headers/body in $HDRS/$BODY. A 200 is added to the
# ledger: the usage it reported, or the fallback charge when it reported none.
STATUS=""
chat() {
  local agent="$1" model="$2" tokens="$3" fail="${4:-}"
  local args=(-s -D "$HDRS" -o "$BODY" -w '%{http_code}' -X POST "${GW}/v1/chat/completions"
    -H "Content-Type: application/json" -H "X-Mock-Total-Tokens: ${tokens}"
    -d "{\"model\":\"${model}\",\"messages\":[{\"role\":\"user\",\"content\":\"hello\"}]}")
  [ "$agent" != none ] && args+=(-H "Authorization: Bearer ${TOKEN[$agent]}")
  [ -n "$fail" ] && args+=(-H "X-Mock-Status: ${fail}")
  STATUS="$(curl "${args[@]}" || echo 000)"
  if [ "$STATUS" = 200 ]; then
    RL_ON_ADMITTED=$(( RL_ON_ADMITTED + $(grep -ci '^x-ratelimit' "$HDRS" || true) ))
    local used
    used="$(jq -r '.usage.total_tokens // empty' "$BODY")"
    # No usage, or zero, is charged the fixed fallback.
    { [ -z "$used" ] || [ "$used" = 0 ]; } && used="$MISSING_CHARGE"
    LEDGER["$agent|$model"]=$(( ${LEDGER["$agent|$model"]:-0} + used ))
  fi
  return 0
}

# header <name> — the value of a response header from the last chat call.
header() { grep -i "^$1:" "$HDRS" | head -1 | sed 's/^[^:]*: *//' | tr -d '\r'; }

# budget <agent> <model> — the derived counter against the per-agent budget.
budget() {
  local used="${LEDGER["$1|$2"]:-0}"
  info "Spent so far: ${used} tokens ($(( (200 * used + MAX_PER_AGENT) / (2 * MAX_PER_AGENT) ))% of budget) — agent-$1 on $2, derived from reported usage"
}

served()       { curl -s "${MODEL}/__count" | jq -r '.served'; }
served_model() { curl -s "${MODEL}/__count" | jq -r --arg m "$1" '.by_model[$m] // 0'; }
reset_served() { curl -s -X POST "${MODEL}/__reset" >/dev/null; }

# expect <label> <actual> <expected>
expect() {
  if [ "$2" = "$3" ]; then ok "$1 → $2"; else bad "$1 → got '$2', expected '$3'"; fi
}

# ---------------------------------------------------------------------------
for tool in docker cargo python3 openssl curl jq; do
  command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
done

step "generating agent tokens and JWKS"
./jwt/generate.sh >/dev/null
ok "agent-blue, agent-green, nosub + jwks.json"

step "starting sidecars (docker compose)"
docker compose up -d --wait >/dev/null
ok "jwt-issuer :8889 and mock-model :9101 healthy"

step "building/resolving the Praxis binary (first run ~5-10 min)"
GATEWAY_BIN="$(./build-praxis.sh)"
[ -x "$GATEWAY_BIN" ] || die "praxis binary not found at '$GATEWAY_BIN'"
ok "$GATEWAY_BIN"

step "launching gateway on :8096"
nohup "$GATEWAY_BIN" -c praxis.yaml > "$GATEWAY_LOG" 2>&1 & GW_PID=$!
wait_port 127.0.0.1 8096 30 || die "gateway did not start (see $GATEWAY_LOG)"
ok "gateway listening (log: $GATEWAY_LOG)"
GATEWAY_UP=$SECONDS

declare -A TOKEN=(
  [blue]="$(cat jwt/tokens/agent-blue.jwt)"
  [green]="$(cat jwt/tokens/agent-green.jwt)"
  [nosub]="$(cat jwt/tokens/nosub.jwt)"
)

# ---------------------------------------------------------------------------
# Walkthrough verification, built up milestone by milestone.
# ---------------------------------------------------------------------------

step "#1 Accounting — each admitted call spends the tokens the model reports"
reset_served
# Different amounts per call, so the counter visibly moves by usage, not by one.
for tokens in 20 30 40; do
  chat blue small "$tokens"
  expect "agent-blue chat reporting $tokens tokens" "$STATUS" 200
  budget blue small
done
expect "budget used (derived) = 20 + 30 + 40" "${LEDGER["blue|small"]}" 90
expect "model served 3 inferences" "$(served)" 3

step "#2 Admission gate — once the budget is spent, the next call is denied"
budget blue small
chat blue small 10
expect "agent-blue chat (budget spent) → 429" "$STATUS" 429
expect "the model served nothing for the denied call" "$(served)" 3
expect "denial code" "$(jq -r '.code' "$BODY")" ratelimit.exceeded
expect "X-Policy-Violation" "$(header X-Policy-Violation)" ratelimit.exceeded
retry="$(header Retry-After)"
[[ "$retry" =~ ^[0-9]+$ ]] && [ "$retry" -ge 1 ] && [ "$retry" -le 600 ] \
  && ok "Retry-After → $retry (seconds, within the 600s window)" \
  || bad "Retry-After → '$retry', expected 1..600"
limit="$(header X-RateLimit-Limit)"
expect "X-RateLimit-Limit leads with the per-agent budget" "${limit%%,*}" "$MAX_PER_AGENT"
info "X-RateLimit-Limit: $limit"
expect "X-RateLimit-Remaining" "$(header X-RateLimit-Remaining)" 0
reset="$(header X-RateLimit-Reset)"
[[ "$reset" =~ ^[0-9]+$ ]] && [ "$reset" -le 600 ] \
  && ok "X-RateLimit-Reset → $reset (seconds until the counter resets)" \
  || bad "X-RateLimit-Reset → '$reset', expected 0..600"
expect "no X-RateLimit-* header on any admitted response" "$RL_ON_ADMITTED" 0

step "#3 Per-agent, per-model budgets — keyed on the verified agent and the model"
reset_served
# agent-blue is throttled on `small`. agent-green is a different agent, so it has its
# own budget on the same model. (Kept under the shared `small` limit, step 4's subject.)
for tokens in 20 30; do
  chat green small "$tokens"
  expect "agent-green chat on small reporting $tokens tokens, while agent-blue is throttled" "$STATUS" 200
  budget green small
done
chat blue small 10
expect "agent-blue is still throttled on small" "$STATUS" 429
# agent-blue exhausted `small`, but its budget on another model is its own.
for tokens in 30 30; do
  chat blue large "$tokens"
  expect "agent-blue chat on large reporting $tokens tokens (exhausted on small)" "$STATUS" 200
  budget blue large
done
expect "agent-green's spend is its own (derived)" "${LEDGER["green|small"]}" 50
expect "agent-blue's spend on large is its own (derived)" "${LEDGER["blue|large"]}" 60
expect "agent-blue's small budget is untouched by large (derived)" "${LEDGER["blue|small"]}" 90
expect "model served 2 small (green) and 2 large (blue)" "$(served_model small)/$(served_model large)" "2/2"

step "#4 Shared model limit — together the agents spend the model's own budget"
reset_served
# The shared `small` counter holds agent-blue's 90 and agent-green's 50 so far (140 of
# 150). One more admitted call fills it, while agent-green's own budget has room.
chat green small 10
expect "agent-green chat on small reporting 10 tokens" "$STATUS" 200
budget green small
chat green small 10
expect "agent-green's next call on small → 429, though its own budget has room" "$STATUS" 429
expect "denial code" "$(jq -r '.code' "$BODY")" ratelimit.exceeded
expect "the model served nothing for the denied call" "$(served_model small)" 1
limit="$(header X-RateLimit-Limit)"
expect "X-RateLimit-Limit leads with the shared model budget" "${limit%%,*}" "$SHARED_SMALL"
info "X-RateLimit-Limit: $limit (step 2's per-agent denial led with $MAX_PER_AGENT)"
expect "agent-green's own spend is still under its budget (derived)" "${LEDGER["green|small"]}" 60
chat green large 30
expect "agent-green chat on large (another model, unaffected) → 200" "$STATUS" 200
expect "model served 1 small and 1 large" "$(served_model small)/$(served_model large)" "1/1"

step "#5 Missing usage — a completion that reports none is charged a fixed fallback"
reset_served
# agent-green on `medium`, a model nobody has used (so its budget is untouched).
chat green medium none
expect "completion with no usage → 200" "$STATUS" 200
budget green medium
chat green medium 0
expect "completion reporting zero tokens → 200" "$STATUS" 200
budget green medium
chat green medium 10
expect "completion reporting 10 tokens → 200" "$STATUS" 200
budget green medium
# 40 + 40 + 10 = 90. Had either report been free, the counter would sit below the
# budget and this call would still be admitted.
chat green medium 10
expect "next call → 429 (the fallback charged both reports)" "$STATUS" 429
expect "the model served only the 3 admitted calls" "$(served_model medium)" 3
grep -q "reported no token usage" "$GATEWAY_LOG" \
  && ok "gateway log warned that missing_usage_charge was applied" \
  || bad "no missing-usage warning in $GATEWAY_LOG"

step "#6 Uncharged outcomes — a failed call and a pre-model denial spend no budget"
reset_served
# agent-blue on `medium`, also untouched. Neither the failure nor the denial below may
# spend any of its 90 tokens.
chat blue medium none 500
expect "upstream failure → 500" "$STATUS" 500
budget blue medium
chat none medium 50
expect "no credential → 401 (denied before the model)" "$STATUS" 401
# If either had been charged, these three 30-token calls could not all be admitted.
for n in 1 2 3; do
  chat blue medium 30
  expect "agent-blue chat on medium reporting 30 tokens ($n/3)" "$STATUS" 200
  budget blue medium
done
chat blue medium 10
expect "next call → 429 (exactly 90 tokens were spent)" "$STATUS" 429
expect "model ran for the failed call and the 3 admitted calls, not the denials" "$(served_model medium)" 4

step "#7 Best-effort budget — a call admitted under the limit can finish above it"
reset_served
# agent-green on `xlarge`, a model nobody has used. The check reads what is already
# committed, not what a response will report, so the second call is admitted at 80/90.
chat green xlarge 80
expect "agent-green chat on xlarge reporting 80 tokens → 200" "$STATUS" 200
budget green xlarge
chat green xlarge 80
expect "second call, admitted while 80 < 90 → 200" "$STATUS" 200
budget green xlarge
expect "the budget finished above its limit (derived)" "${LEDGER["green|xlarge"]}" 160
chat green xlarge 10
expect "the next call → 429" "$STATUS" 429
expect "the model served the 2 admitted calls" "$(served_model xlarge)" 2
info "max is not a hard ceiling: one large completion can overshoot it"

step "#8 Trust basis — no verified identity, no budget"
reset_served
# `small`'s shared budget is already spent (step 4). A caller with no verified identity
# must not even reach the limiter: it is turned away at the identity gate (401), not
# counted against any budget (which would be a 429).
chat none small 50
expect "no credential, on a model whose shared budget is spent → 401 (not 429)" "$STATUS" 401
expect "the credential-less call is stopped by the identity gate" "$(header X-Policy-Violation)" auth.missing_credential
chat nosub small 50
expect "valid token with no subject → 401 (not 429)" "$STATUS" 401
expect "the subject-less token is stopped by the identity gate" "$(header X-Policy-Violation)" auth.mapping_failed
chat nosub medium 50
expect "valid token with no subject, on a fresh model → 401" "$STATUS" 401
expect "the model saw none of the unidentified calls" "$(served)" 0

# ---------------------------------------------------------------------------
# Counters expire with the 600s window (token-policy.yaml). A run that gets close to it
# could see a counter reset mid-demo and an expected 429 come back a 200.
elapsed=$(( SECONDS - GATEWAY_UP ))
if [ "$elapsed" -ge 540 ]; then
  bad "run took ${elapsed}s, too close to the 600s window: counters may have reset"
else
  info "walkthrough took ${elapsed}s of the 600s counter window"
fi

echo
if [ "$fails" -eq 0 ]; then
  printf "\033[1;32mAll token rate-limit checks passed.\033[0m\n"
else
  die "$fails check(s) failed — see $GATEWAY_LOG"
fi
