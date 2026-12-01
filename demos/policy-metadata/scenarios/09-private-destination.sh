#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Without the demo's opt-in, the host refuses the loopback source. The policy
# document cannot grant itself that access.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "Private destinations are not permitted (the default)"
sed 's/allow_private_idp: true/allow_private_idp: false/' \
  "$DEMO_DIR/config/praxis.yaml" >"$DEMO_DIR/out/praxis-private-refused.yaml"
_check "the opt-in is off" 1 "$(grep -c 'allow_private_idp: false' "$DEMO_DIR/out/praxis-private-refused.yaml")"
fresh_gateway out/praxis-private-refused.yaml
call alice

expect_status 403
expect_violation metadata.rejected_destination
expect_account_calls 0
expect_report_calls 0

finish
