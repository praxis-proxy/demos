#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Failures are counted per username and caller address. A guesser locks out
# only its own address: Alice signing in from elsewhere is unaffected, and the
# locked address's guesses never reach the verification service.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

ATTACKER=203.0.113.7
OFFICE=198.51.100.4

fresh_gateway

step "Three wrong passwords for Alice from $ATTACKER"
for guess in guess-1 guess-2 guess-3; do
  call /step3/ alice "$guess" "$ATTACKER"
  expect_status 401
done
expect_verify_calls 3

step "Now even her correct password is refused from that address"
call /step3/ alice "$ALICE" "$ATTACKER"
expect_status 401
expect_violation auth.too_many_failures
expect_challenge

step "Further guesses from it never reach the verification service"
call /step3/ alice guess-4 "$ATTACKER"
expect_violation auth.too_many_failures
expect_verify_calls 3

step "Alice from $OFFICE signs in normally"
call /step3/ alice "$ALICE" "$OFFICE"
expect_status 200
expect_app_saw user alice

finish
