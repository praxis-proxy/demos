# shellcheck shell=bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Shared helpers, sourced by each scenario. Every `expect_*` prints the claim it
# checks, and the scenario exits non-zero if any claim failed.

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GATEWAY="http://127.0.0.1:8097"
ACCOUNT="http://127.0.0.1:9130"
REPORTS="http://127.0.0.1:9131"
FAILED=0
LAST_STATUS="" LAST_HEADERS="" LAST_BODY="" LAST_SECONDS=""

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

# Start from an empty cache and empty receipts. Takes an optional config.
fresh_gateway() {
  "$DEMO_DIR/tools/gateway.sh" start "${1:-}"
  reset_receipts
}

reset_receipts() {
  curl -sf -X DELETE "$ACCOUNT/_requests" >/dev/null
  curl -sf -X DELETE "$REPORTS/_requests" >/dev/null
}

# call <name> [extra curl args...]: a request with <name>'s API key. An empty
# name sends no key.
call() {
  local name="$1" headers="$DEMO_DIR/out/headers" body="$DEMO_DIR/out/body" out
  shift
  local args=("$@")
  [ -z "$name" ] || args+=(-H "Authorization: Bearer acct-$name-demo")
  # ${a[@]+...}: an empty array is unset under `set -u` in bash 3.2.
  out="$(curl -s --max-time 10 -D "$headers" -o "$body" -w '%{http_code} %{time_total}' \
    ${args[@]+"${args[@]}"} "$GATEWAY/reports/q3")" || true
  LAST_STATUS="${out%% *}" LAST_SECONDS="${out##* }"
  LAST_HEADERS="$(tr -d '\r' <"$headers")" LAST_BODY="$(cat "$body")"
  printf '  %s → HTTP %s  %s\n' "${name:-anonymous}" "$LAST_STATUS" "$LAST_BODY"
}

set_account() { curl -sf -X PUT "$ACCOUNT/_accounts/$1" -d "$2" >/dev/null; }

# Audit events for completed callouts, one JSON object per line.
callouts() {
  sed $'s/\x1b\\[[0-9;]*m//g' "$DEMO_DIR/out/gateway.log" \
    | sed -n 's/.*metadata callout completed audit_event=//p'
}

expect_status() { _check "HTTP $1" "$1" "$LAST_STATUS"; }

expect_violation() {
  local got
  got="$(printf '%s\n' "$LAST_HEADERS" | awk 'tolower($1) == "x-policy-violation:" {print $2}')"
  _check "violation $1" "$1" "$got"
}

# The reason the caller was given, so a scenario knows which rule denied it.
expect_reason() {
  local got
  case "$LAST_BODY" in *"$1"*) got="$1" ;; *) got="$LAST_BODY" ;; esac
  _check "reason: $1" "$1" "$got"
}

expect_account_calls() {
  _check "account service received $1 request(s)" "$1" "$(curl -sf "$ACCOUNT/_requests" | jq length)"
}

expect_report_calls() {
  _check "reports API received $1 request(s)" "$1" "$(curl -sf "$REPORTS/_requests" | jq length)"
}

# expect_json <claim> <expected> <url> <jq filter>
expect_json() { _check "$1" "$2" "$(curl -sf "$3" | jq -r "$4")"; }

# expect_callout <jq filter> <expected>: the most recent audit event.
expect_callout() {
  _check "audit event: $1 = $2" "$2" "$(callouts | tail -1 | jq -r "$1")"
}

expect_within() {
  _check "answered within $1s (took ${LAST_SECONDS}s)" yes \
    "$(awk -v t="$LAST_SECONDS" -v max="$1" 'BEGIN {print (t <= max) ? "yes" : "no"}')"
}
