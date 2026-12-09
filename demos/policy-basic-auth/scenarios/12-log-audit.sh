#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# No password reaches the gateway's log, even at debug level. One gateway at
# RUST_LOG=debug replays every credential path the other scenarios use, then
# its log is searched for each password, each guess, and each base64
# credential, plain and JSON-escaped.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

restore() { "$DEMO_DIR/tools/services.sh" start verify; }

GUESSES="not-her-password guess-1 guess-2 guess-3"

step "Replay every credential path at debug level"
RUST_LOG=debug fresh_gateway
for path in /step1/ /step2/ /step3/; do call "$path" alice "$ALICE"; done
call /step1/ alice not-her-password
call /step1/ mallory not-her-password
call /step2/ carol "$CAROL"
call /step2/admin bob "$BOB"
for guess in guess-1 guess-2 guess-3; do call /step3/ alice "$guess" 203.0.113.7; done
call /step3/ alice "$ALICE" 203.0.113.7

"$DEMO_DIR/tools/services.sh" stop verify
trap restore EXIT
call /step3/ bob "$BOB"

printf 'alice:$apr1$demo$Ik3wBxmJ0l1Ff0iTqTQ0v/\n' | edit_working_copy htpasswd
sleep 3
call /step1/ alice "$ALICE"

# Search a file, not a pipe: under pipefail, grep -q closing a pipe early
# makes the writer fail with SIGPIPE, and a match would read as a miss.
log="$DEMO_DIR/out/gateway.plain.log"
sed $'s/\x1b\\[[0-9;]*m//g' "$DEMO_DIR/out/gateway.log" >"$log"
in_file() { grep -qF -- "$2" "$1"; }

step "Controls: the search finds what is there"
_check "debug lines naming the rejected user are present" yes \
  "$(in_file "$log" 'basic: credential rejected user_id=' && echo yes || echo no)"
planted="$DEMO_DIR/out/gateway.planted.log"
{ echo "planted-secret"; cat "$log"; } >"$planted"
_check "a secret planted on the first line is found" yes \
  "$(in_file "$planted" planted-secret && echo yes || echo no)"

step "No password, guess or base64 credential appears in the log"
secrets=()
for pair in "alice:$ALICE" "bob:$BOB" "carol:$CAROL" "mallory:not-her-password"; do
  secrets+=("${pair#*:}")
done
for guess in $GUESSES; do secrets+=("$guess"); done
for pair in "alice:$ALICE" "bob:$BOB" "carol:$CAROL" "alice:not-her-password" \
  "mallory:not-her-password" alice:guess-1 alice:guess-2 alice:guess-3; do
  encoded="$(printf '%s' "$pair" | base64)"
  secrets+=("$encoded" "${encoded//\//\\/}")
done
found=0
for secret in "${secrets[@]}"; do
  if in_file "$log" "$secret"; then
    printf '  found in the log: %s\n' "$secret"
    found=$((found + 1))
  fi
done
_check "secrets found in out/gateway.log (searched ${#secrets[@]})" 0 "$found"

finish
