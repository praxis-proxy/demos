#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Alice's Daybreak entitlement is revoked at the metering service. Her API key
# and the policy stay the same. After the 5s cache TTL she gets the default key.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

daybreak="$(key_digest daybreak/openai-provider/token)"
default="$(key_digest openai-provider/token)"
latest() { curl -sf "$OPENAI/_requests" | jq -r '.[-1].authorization_digest'; }

step "Alice uses her Daybreak key"
fresh_gateway
call alice gpt-4o
expect_status 200
_check "Daybreak key" "$daybreak" "$(latest)"

step "Metering moves her to the default key; the cached answer still holds"
entitle alice '{"hasAccess": true, "credentials": ["openai_default", "anthropic_default"],
  "providerKeyAliases": {"openai": "openai_default", "anthropic": "anthropic_default"}}'
call alice gpt-4o
expect_status 200
_check "still the Daybreak key" "$daybreak" "$(latest)"

step "After the TTL the same caller gets the default key, with no reload"
sleep 6
call alice gpt-4o
expect_status 200
_check "default key" "$default" "$(latest)"
expect_calls "$METERING" "metering" 2

finish
