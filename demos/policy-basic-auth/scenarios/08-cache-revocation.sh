#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# The gateway reuses the service's answer for 4s. A user disabled at the service
# keeps working until that cached answer expires, and is refused after.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

restore() { set_user alice '{"valid": true}'; }
trap restore EXIT

step "Alice is served, and the answer is cached"
fresh_gateway
call /step3/ alice "$ALICE"
expect_status 200
expect_verify_calls 1

step "The service disables Alice. The cached answer still admits her"
set_user alice '{"valid": false}'
call /step3/ alice "$ALICE"
expect_status 200
expect_verify_calls 1

step "Once the entry expires, the service is asked again and refuses her"
poll_until_status 401 7 /step3/ alice "$ALICE"
expect_status 401
expect_violation auth.invalid_credentials
expect_verify_calls 2

finish
