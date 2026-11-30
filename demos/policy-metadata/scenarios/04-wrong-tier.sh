#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Carol is active but on the free tier. The CEL step reads the fetched tier.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "Carol (active, free) asks for a report"
fresh_gateway
call carol -H "x-account-tier: gold"

expect_status 403
expect_reason "CEL expression evaluated to false"
expect_account_calls 1
expect_report_calls 0

finish
