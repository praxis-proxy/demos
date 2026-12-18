#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Each bind, allowed or refused, writes one audit line: which secret, which
# router, cluster and candidate, and the outcome. No key appears in the log.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "A few requests: two binds, two refusals"
fresh_gateway
call alice gpt-4o
call bob claude-sonnet
call carol gpt-4o
call bob legacy-model

step "The audit lines"
lines="$(binds)"
printf '%s\n' "$lines" | sed -E 's/^.*(outcome=)/    \1/' | cut -c1-200
_check "one line per request" 4 "$(printf '%s\n' "$lines" | grep -c .)"
_check "Alice: openai_daybreak" openai_daybreak "$(field "$(sed -n 1p <<<"$lines")" secret)"
_check "Bob: anthropic_default" anthropic_default "$(field "$(sed -n 2p <<<"$lines")" secret)"
_check "router named" intelligent_route "$(field "$(sed -n 1p <<<"$lines")" router)"
_check "Carol: refused" credential.reference_not_allowed "$(field "$(sed -n 3p <<<"$lines")" outcome)"
_check "legacy: refused" credential.reference_undeclared "$(field "$(sed -n 4p <<<"$lines")" outcome)"

step "No secret value in the log"
leaked=0
for value in sk-openai-default-DEMO sk-openai-daybreak-DEMO sk-ant-default-DEMO sk-legacy-DEMO \
  metering-service-demo-token ent-alice-demo ent-bob-demo ent-carol-demo; do
  if gateway_log | grep -qF "$value"; then
    echo "    found: $value"
    leaked=1
  fi
done
_check "no key, token or caller API key in out/gateway.log" 0 "$leaked"

finish
