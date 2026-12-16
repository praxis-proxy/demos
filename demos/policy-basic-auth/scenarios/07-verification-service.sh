#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Step 3 keeps no password file. The gateway sends the username and password to
# the verification service and uses its answer, including the user's roles.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

fresh_gateway

step "Alice signs in through the verification service"
call /step3/ alice "$ALICE"
expect_status 200
expect_verify_calls 1
expect_json "service checked user alice" alice "$VERIFY/_requests" '.[-1].user_id'
expect_json "service received a password" true "$VERIFY/_requests" '.[-1].password_received'
expect_app_saw user alice
expect_app_saw authorization false

finish
