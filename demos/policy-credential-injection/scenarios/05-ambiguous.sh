#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Dave's entitlement leaves both OpenAI keys allowed. PPE does not pick one.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "Dave is entitled to both OpenAI keys"
fresh_gateway
call dave gpt-4o
expect_status 503
expect_violation credential.reference_ambiguous
expect_calls "$OPENAI" "OpenAI" 0

finish
