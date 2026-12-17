#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Same model, same route, same routing decision. The metering service, asked
# during authorization, decides which OpenAI key each caller gets.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "Alice (Daybreak) and Bob (default) both ask for gpt-4o"
fresh_gateway
call alice gpt-4o
expect_status 200
alice_bind="$(binds | tail -1)"
call bob gpt-4o
expect_status 200
bob_bind="$(binds | tail -1)"

expect_calls "$METERING" "metering" 2
expect_json "Alice's request carried the Daybreak key" "$(key_digest daybreak/openai-provider/token)" \
  "$OPENAI/_requests" '.[0].authorization_digest'
expect_json "Bob's request carried the default key" "$(key_digest openai-provider/token)" \
  "$OPENAI/_requests" '.[1].authorization_digest'
_check "both binds had the same candidate" "$(field "$alice_bind" candidate)" "$(field "$bob_bind" candidate)"
_check "both binds had the same reference" "$(field "$alice_bind" reference)" "$(field "$bob_bind" reference)"
_check "Alice bound openai_daybreak" openai_daybreak "$(field "$alice_bind" secret)"
_check "Bob bound openai_default" openai_default "$(field "$bob_bind" secret)"

finish
