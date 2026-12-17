#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# The router picks the provider; PPE gives the request that provider's key, in
# that provider's format. The caller's own credentials never leave the gateway.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "Alice asks for gpt-4o, and also sends her own x-api-key"
fresh_gateway
call alice gpt-4o -H "x-api-key: sk-caller-supplied"
expect_status 200
expect_calls "$OPENAI" "OpenAI" 1
expect_json "OpenAI got a bearer token" Bearer "$OPENAI/_requests" '.[0].authorization_scheme'
expect_json "it is Alice's Daybreak key" "$(key_digest daybreak/openai-provider/token)" \
  "$OPENAI/_requests" '.[0].authorization_digest'
expect_json "the caller's x-api-key did not reach OpenAI" false "$OPENAI/_requests" '.[0].x_api_key'
expect_bind secret openai_daybreak
expect_bind cluster openai

step "Alice asks for claude-sonnet"
call alice claude-sonnet -H "x-api-key: sk-caller-supplied"
expect_status 200
expect_calls "$ANTHROPIC" "Anthropic" 1
expect_json "Anthropic got the Anthropic key in x-api-key" "$(key_digest anthropic-provider/api-key)" \
  "$ANTHROPIC/_requests" '.[0].x_api_key_digest'
expect_json "Anthropic got no Authorization header" false "$ANTHROPIC/_requests" '.[0].authorization'
expect_bind secret anthropic_default
expect_bind cluster anthropic

finish
