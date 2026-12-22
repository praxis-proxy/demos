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
  exec 3>&- 2>/dev/null || true
  return 0
}

# chat <token> <model> <tokens|none> [status]
# One chat completion through the gateway. The model reports exactly <tokens>
# total tokens (or no usage with `none`, or fails with [status]). Prints the HTTP
# status code; the response headers and body are kept in $HDRS and $BODY.
chat() {
  local token="$1" model="$2" tokens="$3" status="${4:-}"
  local args=(-s -D "$HDRS" -o "$BODY" -w '%{http_code}' -X POST "${GW}/v1/chat/completions"
    -H "Content-Type: application/json" -H "X-Mock-Total-Tokens: ${tokens}"
    -d "{\"model\":\"${model}\",\"messages\":[{\"role\":\"user\",\"content\":\"hello\"}]}")
  [ -n "$token" ] && args+=(-H "Authorization: Bearer ${token}")
  [ -n "$status" ] && args+=(-H "X-Mock-Status: ${status}")
  curl "${args[@]}" || echo "000"
}

served()       { curl -s "${MODEL}/__count" | jq -r '.served'; }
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

BLUE="$(cat jwt/tokens/agent-blue.jwt)"
GREEN="$(cat jwt/tokens/agent-green.jwt)"
NOSUB="$(cat jwt/tokens/nosub.jwt)"

# ---------------------------------------------------------------------------
# Walkthrough verification, built up milestone by milestone.
# ---------------------------------------------------------------------------

step "smoke — an agent reaches the model through the gateway"
reset_served
expect "agent-blue chat (small, 10 tokens)" "$(chat "$BLUE" small 10)" 200
expect "model served 1 inference" "$(served)" 1

# ---------------------------------------------------------------------------
echo
if [ "$fails" -eq 0 ]; then
  printf "\033[1;32mAll token rate-limit checks passed.\033[0m\n"
else
  die "$fails check(s) failed — see $GATEWAY_LOG"
fi
