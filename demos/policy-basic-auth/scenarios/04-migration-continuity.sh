#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# The user file carries the same hashes as the .htpasswd file, so moving a
# user from step 1 to step 2 changes nothing for them.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

fresh_gateway

step "Alice signs in on step 1"
call /step1/ alice "$ALICE"
expect_status 200
expect_app_saw user alice

step "The same password works on step 2"
call /step2/ alice "$ALICE"
expect_status 200
expect_app_saw user alice

finish
