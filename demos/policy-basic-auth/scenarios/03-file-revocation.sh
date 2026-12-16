#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Removing a user or changing a password in the .htpasswd file takes effect at
# the next reload, not at once. The gateway rereads the file on the first
# request after refresh_secs (2s).
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "Bob is signed in, then removed from the password file"
fresh_gateway
call /step1/ bob "$BOB"
expect_status 200
grep -v '^bob:' "$DEMO_DIR/out/htpasswd" | edit_working_copy htpasswd
call /step1/ bob "$BOB"
expect_status 200

step "Within the reload interval he is refused"
poll_until_status 401 5 /step1/ bob "$BOB"
expect_status 401
expect_violation auth.invalid_credentials

step "Alice changes her password"
fresh_gateway
sed 's|^alice:.*|alice:$2y$10$Jf.LYnVhS3yni4mNlhAh7eKtD39ZBnYkQVgi.FWgF0Jw1A/oObvQ2|' \
  "$DEMO_DIR/out/htpasswd" | edit_working_copy htpasswd
call /step1/ alice looking-glass-8
expect_status 401

step "Her old password works until the reload, then the new one does"
poll_until_status 401 5 /step1/ alice "$ALICE"
expect_status 401
call /step1/ alice looking-glass-8
expect_status 200
expect_app_saw user alice

finish
