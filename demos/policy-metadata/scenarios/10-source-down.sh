#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# The account service is down. Nobody is let through on a guess.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

restore() { "$DEMO_DIR/tools/services.sh" start account; }

step "The account service is down"
fresh_gateway
"$DEMO_DIR/tools/services.sh" stop account
trap restore EXIT
call alice

expect_status 403
expect_violation metadata.upstream_error
expect_report_calls 0
expect_callout .error_code metadata.upstream_error

finish
