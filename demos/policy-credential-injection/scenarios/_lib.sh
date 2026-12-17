# shellcheck shell=bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Shared helpers, sourced by each scenario. Every `expect_*` prints the claim it
# checks, and the scenario exits non-zero if any claim failed.

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GATEWAY="http://127.0.0.1:8098"
METERING="http://127.0.0.1:9140"
OPENAI="http://127.0.0.1:9141"
ANTHROPIC="http://127.0.0.1:9142"
LOCAL="http://127.0.0.1:9143"
SECRETS="$DEMO_DIR/out/secrets"
FAILED=0
LAST_STATUS="" LAST_HEADERS="" LAST_BODY=""

step() { printf '\n\033[1m%s\033[0m\n' "$1"; }

_check() {
  if [ "$2" = "$3" ]; then
    printf '  \033[32m✓\033[0m %s\n' "$1"
  else
    printf '  \033[31m✗\033[0m %s: expected "%s", got "%s"\n' "$1" "$2" "$3"
    FAILED=1
  fi
}

finish() { exit "$FAILED"; }

# Start from fresh keys, entitlements, cache and receipts. Takes an optional
# config.
fresh_gateway() {
  "$DEMO_DIR/tools/gateway.sh" start "${1:-}"
  curl -sf -X POST "$METERING/_reset" >/dev/null
  reset_receipts
}

reset_receipts() {
  local url
  for url in "$METERING" "$OPENAI" "$ANTHROPIC" "$LOCAL"; do
    curl -sf -X DELETE "$url/_requests" >/dev/null
  done
}

# call <name> <model> [extra curl args...]: a chat completion with <name>'s
# API key. An empty name sends no key.
call() {
  local name="$1" model="$2" headers="$DEMO_DIR/out/headers" body="$DEMO_DIR/out/body"
  shift 2
  local args=("$@")
  [ -z "$name" ] || args+=(-H "Authorization: Bearer ent-$name-demo")
  # ${a[@]+...}: an empty array is unset under `set -u` in bash 3.2.
  LAST_STATUS="$(curl -s --max-time 10 -D "$headers" -o "$body" -w '%{http_code}' \
    -H 'Content-Type: application/json' \
    -d "{\"model\": \"$model\", \"messages\": [{\"role\": \"user\", \"content\": \"hi\"}]}" \
    ${args[@]+"${args[@]}"} "$GATEWAY/v1/chat/completions")" || true
  LAST_HEADERS="$(tr -d '\r' <"$headers")" LAST_BODY="$(cat "$body")"
  printf '  %s → %s: HTTP %s  %s\n' "${name:-anonymous}" "$model" "$LAST_STATUS" "$LAST_BODY"
}

# entitle <name> <json>: replace <name>'s record at the metering service.
entitle() { curl -sf -X PUT "$METERING/_entitlements/$1" -d "$2" >/dev/null; }

# rotate <path under out/secrets> <value>: replace a key the way a Secret
# volume update does, by renaming a new file over the old one.
rotate() {
  printf '%s' "$2" >"$SECRETS/$1.new"
  mv "$SECRETS/$1.new" "$SECRETS/$1"
}

# First 12 hex digits of SHA-256, as the providers record them.
digest() { printf '%s' "$1" | shasum -a 256 | cut -c1-12; }

# The current value of a key file, as its digest.
key_digest() { digest "$(cat "$SECRETS/$1")"; }

# The gateway log without colour codes.
gateway_log() { sed $'s/\x1b\\[[0-9;]*m//g' "$DEMO_DIR/out/gateway.log"; }

# The routed credential audit lines, one per bind.
binds() { gateway_log | grep 'routed provider credential' || true; }

# field <line> <name>: one key=value field of a log line, unquoted.
field() {
  printf '%s\n' "$1" | sed -nE "s/.*[[:space:]]$2=(\"[^\"]*\"|[^[:space:]]*).*/\\1/p" | tr -d '"'
}

expect_status() { _check "HTTP $1" "$1" "$LAST_STATUS"; }

expect_violation() {
  local got
  got="$(printf '%s\n' "$LAST_HEADERS" | awk 'tolower($1) == "x-policy-violation:" {print $2}')"
  _check "violation $1" "$1" "$got"
}

# expect_calls <service url> <label> <n>
expect_calls() {
  _check "$2 received $3 request(s)" "$3" "$(curl -sf "$1/_requests" | jq length)"
}

# expect_json <claim> <expected> <url> <jq filter>
expect_json() { _check "$1" "$2" "$(curl -sf "$3" | jq -r "$4")"; }

# expect_bind <field> <expected>: the most recent bind audit line.
expect_bind() {
  _check "bind audit: $1 = $2" "$2" "$(field "$(binds | tail -1)" "$1")"
}
