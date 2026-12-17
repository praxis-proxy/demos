#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# One pipeline has one credential owner. A chain that keeps praxis-ai's legacy
# credential_inject beside a binding policy does not load.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "Start the gateway with credential_inject added to the chain"
if "$DEMO_DIR/tools/gateway.sh" start config/praxis-with-credential-inject.yaml 2>/dev/null; then
  started=yes
else
  started=no
fi
_check "the gateway refused to start" no "$started"
_check "the load names both credential owners" yes \
  "$(gateway_log | grep -q "^fatal: .*'credential_inject'.*'policy' binds one" && echo yes || echo no)"
gateway_log | grep -m1 '^fatal:' | sed 's/^/    /' 

finish
