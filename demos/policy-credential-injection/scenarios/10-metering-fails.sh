#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# The entitlement lookup fails closed too. With metering down, or with no
# access, nothing reaches a provider.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

restore() { "$DEMO_DIR/tools/services.sh" start metering; }

step "The metering service is down"
fresh_gateway
"$DEMO_DIR/tools/services.sh" stop metering
trap restore EXIT
call alice gpt-4o
expect_status 403
expect_violation metadata.upstream_error
expect_calls "$OPENAI" "OpenAI" 0
restore
trap - EXIT

step "Frank's record says hasAccess: false"
call frank gpt-4o
expect_status 403
expect_calls "$OPENAI" "OpenAI" 0

finish
