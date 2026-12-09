#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# The verification service is down. Nobody without a cached answer is let in,
# and a cached answer lasts only until it expires.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

restore() { "$DEMO_DIR/tools/services.sh" start verify; }

step "Alice is served, and the answer is cached"
fresh_gateway
call /step3/ alice "$ALICE"
expect_status 200

step "The service goes down. Bob has no cached answer and is refused"
"$DEMO_DIR/tools/services.sh" stop verify
trap restore EXIT
curl -sf -X DELETE "$APP/_requests" >/dev/null
call /step3/ bob "$BOB"
expect_status 401
expect_violation auth.directory_unavailable
expect_app_calls 0

step "Alice is still served from the cache, until it expires"
call /step3/ alice "$ALICE"
expect_status 200
poll_until_status 401 7 /step3/ alice "$ALICE"
expect_status 401
expect_violation auth.directory_unavailable

finish
