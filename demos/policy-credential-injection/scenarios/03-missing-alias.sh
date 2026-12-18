#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Carol's entitlement names no OpenAI key. She is refused, not given the default
# key, and the router does not move her to a provider she does hold a key for.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "Carol (Anthropic only) asks for gpt-4o"
fresh_gateway
call carol gpt-4o
expect_status 403
expect_violation credential.reference_not_allowed
expect_calls "$OPENAI" "OpenAI" 0
expect_calls "$ANTHROPIC" "Anthropic" 0
expect_bind outcome credential.reference_not_allowed

step "Her Anthropic key still works"
call carol claude-sonnet
expect_status 200
expect_calls "$ANTHROPIC" "Anthropic" 1

finish
