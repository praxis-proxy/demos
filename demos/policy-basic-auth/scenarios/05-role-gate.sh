#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# The user file's roles reach policy. The admin subtree requires the admin
# role, and a signed-in user without it is refused without a new challenge:
# a password prompt would not help.
#
# The gate matches the path as the client wrote it. The last step records
# that a non-canonical spelling of the admin path falls to the /step2 rule and
# reaches the app unchanged (README, Limits). If Praxis starts normalizing or
# refusing such paths, that step fails and the README needs updating.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

fresh_gateway

step "Alice has the admin role"
call /step2/admin alice "$ALICE"
expect_status 200
expect_app_saw user alice

step "Bob does not"
reset_receipts
call /step2/admin bob "$BOB"
expect_status 403
expect_violation "routes.http:prefix:/step2/admin.pre_invocation[1]"
expect_no_challenge

step "Nor anywhere under it"
call /step2/admin/users bob "$BOB"
expect_status 403
expect_app_calls 0

step "Limit: a non-canonical spelling of the path is matched as written"
for path in /step2//admin /step2/./admin /step2/%61dmin; do
  reset_receipts
  call "$path" bob "$BOB" "" --path-as-is
  expect_status 200
  expect_app_saw path "$path"
done

finish
