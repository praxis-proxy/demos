#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Carol's record in the user file expired. Her correct password is refused as
# expired, which an .htpasswd line has no way to express.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

fresh_gateway

step "Carol's correct password on step 2"
call /step2/ carol "$CAROL"
expect_status 401
expect_violation auth.credential_expired
expect_challenge

step "The .htpasswd file never had her"
call /step1/ carol "$CAROL"
expect_status 401
expect_violation auth.invalid_credentials

expect_app_calls 0
finish
