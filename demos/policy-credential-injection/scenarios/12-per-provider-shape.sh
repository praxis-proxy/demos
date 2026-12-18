#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# The same story with the per-provider alias shape: each provider family's route
# narrows to the one alias metering returns for that provider.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "Alice and Bob ask for gpt-4o"
fresh_gateway config/praxis-per-provider.yaml
call alice gpt-4o
expect_status 200
call bob gpt-4o
expect_status 200
expect_json "Alice got the Daybreak key" "$(key_digest daybreak/openai-provider/token)" \
  "$OPENAI/_requests" '.[0].authorization_digest'
expect_json "Bob got the default key" "$(key_digest openai-provider/token)" \
  "$OPENAI/_requests" '.[1].authorization_digest'

step "Carol has no OpenAI alias"
call carol gpt-4o
expect_status 403
expect_violation credential.reference_not_allowed
expect_calls "$OPENAI" "OpenAI" 2

finish
