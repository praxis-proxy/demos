#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Alice is suspended between two requests. Her key does not change and the
# policy is not reloaded. The cached answer holds until its TTL, then she is
# denied.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

restore() { set_account alice '{"active": true}'; }
trap restore EXIT

step "Alice works normally"
fresh_gateway
call alice
expect_status 200

step "An administrator suspends Alice at the account service"
set_account alice '{"active": false}'
call alice
expect_status 200
expect_callout .cache hit

step "After the 5s TTL the same key is refused"
sleep 6
call alice
expect_status 403
expect_reason "global.pre_invocation[2]"
expect_callout .cache miss
expect_account_calls 2
expect_report_calls 2

step "Reinstated, she is served again after the TTL"
restore
sleep 6
call alice
expect_status 200

finish
