#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Metering must return the declared secret's name. Erin's record says
# `daybreak`, which names no secret, so it matches nothing and she is refused.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "Erin's entitlement says \"daybreak\", not \"openai_daybreak\""
fresh_gateway
call erin gpt-4o
expect_status 403
expect_violation credential.reference_not_allowed
expect_calls "$OPENAI" "OpenAI" 0

finish
