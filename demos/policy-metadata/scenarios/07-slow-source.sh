#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# The source answers too slowly. Three 500ms attempts are cut off by the 1.2s
# total, and the request is denied.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "Dave's account lookup hangs"
fresh_gateway
call dave

expect_status 403
expect_violation metadata.timeout
expect_within 2
expect_account_calls 3
expect_report_calls 0
expect_callout .error_code metadata.timeout

finish
