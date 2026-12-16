#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# A browser-shaped sign-in on step 1: no credential gets the Basic challenge,
# the right password reaches the app, and the app is told who is calling
# without ever seeing the password. Every step challenges the same way.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

fresh_gateway

step "No credential on any step gets the Basic challenge, not Bearer"
for path in /step1/ /step2/ /step3/; do
  call "$path" "" ""
  expect_status 401
  expect_violation auth.missing_credential
  expect_challenge
done

step "Alice signs in, and claims to be admin in the app's own header"
call /step1/ alice "$ALICE" "" -H "x-remote-user: admin"
expect_status 200
expect_app_saw user alice
expect_app_saw authorization false

step "Control: the app does record an Authorization header when one reaches it"
curl -sf -o /dev/null -H "Authorization: Basic eDp5" "$APP/control"
expect_app_saw authorization true
reset_receipts

step "Paths outside the three steps are refused, whatever header is sent"
for path in / /other; do
  call "$path" "" "" "" -H "x-remote-user: admin"
  expect_status 403
done
expect_app_calls 0

finish
