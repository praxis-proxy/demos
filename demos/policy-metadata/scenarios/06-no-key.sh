#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# A caller with no key is refused before anything is fetched.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "A request with no API key"
fresh_gateway
call ""

expect_status 401
expect_account_calls 0
expect_report_calls 0

finish
