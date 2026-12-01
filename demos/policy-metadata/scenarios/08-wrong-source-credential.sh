#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# The gateway's own credential is wrong, so the source refuses it. Callers are
# denied.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "The gateway holds the wrong account-service token"
ACCOUNT_TOKEN=not-the-token fresh_gateway
call alice

expect_status 403
expect_violation metadata.auth_failed
expect_account_calls 1
expect_report_calls 0

finish
