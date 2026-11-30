#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Bob's key is valid, but his account is suspended.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "Bob (suspended) asks for a report"
fresh_gateway
call bob

expect_status 403
expect_reason "global.pre_invocation[2]"
expect_account_calls 1
expect_report_calls 0
expect_callout .outcome success

finish
