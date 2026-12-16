#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# A wrong password and an unknown username get the same answer, so a client
# cannot tell which usernames exist.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

fresh_gateway

step "Alice with a wrong password"
call /step1/ alice not-her-password
expect_status 401
expect_violation auth.invalid_credentials
expect_challenge

step "A username the file does not have"
call /step1/ mallory not-her-password
expect_status 401
expect_violation auth.invalid_credentials
expect_challenge

expect_app_calls 0
finish
