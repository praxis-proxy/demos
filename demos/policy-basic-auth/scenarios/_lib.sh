# shellcheck shell=bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Shared helpers, sourced by each scenario. Every `expect_*` prints the claim it
# checks, and the scenario exits non-zero if any claim failed.

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GATEWAY="http://127.0.0.1:8098"
APP="http://127.0.0.1:9140"
VERIFY="http://127.0.0.1:9141"
REALM="legacy-app"
FAILED=0
LAST_STATUS="" LAST_HEADERS="" LAST_BODY=""

ALICE="wonderland-7"
BOB="builder-42"
CAROL="expired-99"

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

fresh_gateway() {
  "$DEMO_DIR/tools/gateway.sh" start "${1:-}"
  reset_receipts
}

reset_receipts() {
  curl -sf -X DELETE "$APP/_requests" >/dev/null
  curl -sf -X DELETE "$VERIFY/_requests" >/dev/null
}

# call <path> <user> <password> [caller [curl args...]]: a request as <user>,
# from <caller> when one is named. An empty user sends no credential. The
# caller address goes in X-Forwarded-For, which the gateway trusts from
# loopback, so each address counts as a separate caller.
call() {
  local path="$1" user="$2" password="$3" caller="${4:-}"
  local headers="$DEMO_DIR/out/headers" body="$DEMO_DIR/out/body" args=()
  shift 3
  [ "$#" -eq 0 ] || shift
  [ -z "$user" ] || args+=(-u "$user:$password")
  [ -z "$caller" ] || args+=(-H "X-Forwarded-For: $caller")
  args+=("$@")
  # ${a[@]+...}: an empty array is unset under `set -u` in bash 3.2.
  LAST_STATUS="$(curl -s --max-time 10 -D "$headers" -o "$body" -w '%{http_code}' \
    ${args[@]+"${args[@]}"} "$GATEWAY$path")" || true
  LAST_HEADERS="$(tr -d '\r' <"$headers")" LAST_BODY="$(cat "$body")"
  printf '  %s%s %s → HTTP %s  %s\n' "${user:-anonymous}" "${caller:+ from $caller}" "$path" \
    "$LAST_STATUS" "$LAST_BODY"
}

# poll_until_status <status> <seconds> <call args...>: repeat a call until it
# answers <status> or the deadline passes. Stops at the first match, because
# every refused attempt counts toward the failure limit.
poll_until_status() {
  local want="$1" deadline=$(($(date +%s) + $2))
  shift 2
  while :; do
    call "$@"
    [ "$LAST_STATUS" = "$want" ] && return 0
    [ "$(date +%s)" -lt "$deadline" ] || return 0
    sleep 0.5
  done
}

# edit_working_copy <file in out/>: replace it with stdin in one rename, so a
# reload never reads a half-written file.
edit_working_copy() {
  local target="$DEMO_DIR/out/$1"
  cat >"$target.tmp"
  mv "$target.tmp" "$target"
}

set_user() { curl -sf -X PUT "$VERIFY/_users/$1" -d "$2" >/dev/null; }

header() { printf '%s\n' "$LAST_HEADERS" | awk -v name="$1:" 'tolower($1) == name {sub(/^[^:]*: */, ""); print}'; }

expect_status() { _check "HTTP $1" "$1" "$LAST_STATUS"; }

expect_violation() { _check "violation $1" "$1" "$(header x-policy-violation)"; }

# Exactly one challenge line, the Basic realm. A Bearer challenge would tell a
# browser to send a token instead of prompting for a password.
expect_challenge() {
  _check "challenge: Basic realm=\"$REALM\"" "Basic realm=\"$REALM\"" "$(header www-authenticate)"
}

expect_no_challenge() { _check "no WWW-Authenticate" "" "$(header www-authenticate)"; }

expect_app_calls() {
  _check "app received $1 request(s)" "$1" "$(curl -sf "$APP/_requests" | jq length)"
}

expect_verify_calls() {
  _check "verification service received $1 request(s)" "$1" "$(curl -sf "$VERIFY/_requests" | jq length)"
}

expect_json() { _check "$1" "$2" "$(curl -sf "$3" | jq -r "$4")"; }

expect_app_saw() { expect_json "app saw $1 = $2" "$2" "$APP/_requests" ".[-1].$1"; }
