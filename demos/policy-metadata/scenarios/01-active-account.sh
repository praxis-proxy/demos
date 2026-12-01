#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Alice's account is active and gold, so her request reaches the API. The
# upstream gets the fetched tier, whatever the caller claimed.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "Alice (active, gold) asks for a report and claims tier=platinum"
fresh_gateway
call alice -H "x-account-tier: platinum"

expect_status 200
expect_account_calls 1
expect_json "the source got the gateway's own credential" true "$ACCOUNT/_requests" '.[0].authorized'
expect_json "only Alice's account was looked up" /v1/accounts/alice "$ACCOUNT/_requests" '.[0].path'
expect_json "upstream sees the fetched tier" gold "$REPORTS/_requests" '.[0].tier'
expect_json "upstream never sees the API key" null "$REPORTS/_requests" '.[0].authorization'
expect_callout .outcome success
expect_callout .cache miss

finish
