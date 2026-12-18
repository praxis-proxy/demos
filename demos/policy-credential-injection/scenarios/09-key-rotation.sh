#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# The Daybreak key is rotated on disk, as a Secret volume update does. The next
# requests use the new key. The gateway is not restarted and the policy is not
# reloaded: the audit generation counts policy loads, and it stays the same.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

latest() { curl -sf "$OPENAI/_requests" | jq -r '.[-1].authorization_digest'; }

step "Alice uses the current Daybreak key"
fresh_gateway
pid="$(cat "$DEMO_DIR/out/gateway.pid")"
call alice gpt-4o
expect_status 200
_check "current key" "$(key_digest daybreak/openai-provider/token)" "$(latest)"
before="$(field "$(binds | tail -1)" generation)"

step "The key file is replaced"
rotate daybreak/openai-provider/token sk-openai-daybreak-ROTATED
rotated="$(digest sk-openai-daybreak-ROTATED)"
for _ in $(seq 1 20); do
  sleep 0.5
  call alice gpt-4o >/dev/null
  [ "$(latest)" = "$rotated" ] && break
done
call alice gpt-4o
expect_status 200
_check "the rotated key is sent" "$rotated" "$(latest)"
_check "the same gateway process" "$pid" "$(cat "$DEMO_DIR/out/gateway.pid")"
after="$(field "$(binds | tail -1)" generation)"
_check "the same policy generation: no reload" "$before" "$after"

finish
