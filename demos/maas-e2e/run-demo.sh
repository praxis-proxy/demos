#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# The demo entry: bring up the cluster (gateway + mocks + providers), start
# the port-forwards, run the smoke checks, then the acceptance suite. Exits
# non-zero if the smoke or the acceptance run fails.
#
#   ./run-demo.sh                 everything; first run ~25-40 min (the gateway
#                                 build ≈ 9 min; ollama model pulls run in the
#                                 background), the acceptance suite ~20-30 min
#   SKIP_ACCEPTANCE=1 ./run-demo.sh   bring up + smoke only
#   ACCEPTANCE_ONLY="01 06" ./run-demo.sh   a subset of the acceptance checks
#
# The cluster is left running for manual exploration (tools/portforward.sh,
# tools/call.sh, the scenarios); the EXIT trap stops the port-forwards and
# prints the tear-down hint. tools/down.sh removes everything.
set -euo pipefail

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$DEMO_DIR"

for tool in podman kind kubectl helm jq envsubst perl git yq shasum; do
  command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 1; }
done

# Before anything can fail, so a partial start is not left dangling silently.
cleanup() {
  "$DEMO_DIR/tools/portforward.sh" stop >/dev/null 2>&1 || true
  echo
  echo "cluster '${CLUSTER:-maas-ppe}' left running: tools/portforward.sh start for Mac access, tools/down.sh to remove"
}
trap cleanup EXIT

"$DEMO_DIR/tools/up.sh"

echo
echo "━━━ port-forwards ━━━"
"$DEMO_DIR/tools/portforward.sh" start

echo
echo "━━━ smoke ━━━"
"$DEMO_DIR/tools/smoke.sh"

if [ "${SKIP_ACCEPTANCE:-0}" != 1 ]; then
  echo
  echo "━━━ acceptance ━━━"
  if [ -n "${ACCEPTANCE_ONLY:-}" ]; then
    ONLY="$ACCEPTANCE_ONLY" "$DEMO_DIR/tools/acceptance.sh"
  else
    "$DEMO_DIR/tools/acceptance.sh"
  fi
fi

echo
echo "demo complete. Try the flows by hand: see the scenario map in README.md;"
echo "each scenario runs standalone against the live environment."
