#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Build the gateway, start the mock services and run every scenario. Exits
# non-zero if any scenario failed.
#
#   ./run-demo.sh          all scenarios
#   ./run-demo.sh 01 05    the named ones
set -euo pipefail

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$DEMO_DIR"

for tool in cargo curl jq python3; do
  command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 1; }
done

# Before anything can fail, so a partial start is torn down too.
cleanup() {
  tools/gateway.sh stop || true
  tools/services.sh stop account || true
  tools/services.sh stop reports || true
}
trap cleanup EXIT

echo "Building the gateway (several minutes the first time)"
(cd gateway && cargo build --release --locked --quiet)

tools/services.sh start account
tools/services.sh start reports

scenarios=()
if [ "$#" -eq 0 ]; then
  scenarios=(scenarios/[0-9]*.sh)
else
  for number in "$@"; do
    matched=("scenarios/$number"-*.sh)
    [ -f "${matched[0]}" ] || { echo "no scenario $number" >&2; exit 2; }
    scenarios+=("${matched[0]}")
  done
fi

failed=()
for scenario in "${scenarios[@]}"; do
  printf '\n\033[1;36m━━━ %s ━━━\033[0m\n' "$(basename "$scenario" .sh)"
  "$scenario" || failed+=("$(basename "$scenario" .sh)")
done

echo
if [ "${#failed[@]}" -gt 0 ]; then
  printf 'failed: %s\n' "${failed[*]}" >&2
  exit 1
fi
echo "${#scenarios[@]} scenario(s) passed"
