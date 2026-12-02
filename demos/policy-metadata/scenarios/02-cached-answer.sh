#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# A repeat within the TTL is served from the gateway's cache, and one caller's
# answer is never used for another.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "Alice asks twice"
fresh_gateway
call alice
call alice

expect_status 200
expect_account_calls 1
expect_report_calls 2
expect_callout .cache hit

step "Carol's request is not answered from Alice's entry"
call carol

expect_status 403
expect_reason "CEL expression evaluated to false"
expect_account_calls 2
expect_callout .cache miss

finish
