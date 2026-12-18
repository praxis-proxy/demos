#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# The router names a Secret that the policy does not declare. Its file sits under
# the mount, and is still never read: a reference is not a path.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "Bob asks for legacy-model, whose candidate names grid/legacy-provider/token"
fresh_gateway
_check "the key file exists under the mount" yes "$([ -f "$SECRETS/legacy-provider/token" ] && echo yes || echo no)"
call bob legacy-model
expect_status 503
expect_violation credential.reference_undeclared
expect_calls "$OPENAI" "OpenAI" 0

finish
