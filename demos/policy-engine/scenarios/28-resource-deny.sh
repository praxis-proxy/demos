#!/usr/bin/env bash
# Alice (engineer) calls resources/read for hr://employees/compensation.
# Expected:
#
#   * Gateway returns an MCP JSON-RPC error (HTTP 200 + error envelope,
#     code -32001) — the same deny shape as tool and prompt calls
#   * The resource route's require(role.hr) blocks Alice (she has
#     role.engineer, not role.hr)
#   * MCP server NEVER sees the request — gateway short-circuits
#
# This is the resource equivalent of scenario 16 (prompt identity deny),
# exercising the same require(role.hr) rule on the compensation resource
# route.

set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "Alice (engineer) → resources/read(hr://employees/compensation)"
note "Expected: HTTP 200 + JSON-RPC error -32001, violation=routes.resource:hr://employees/compensation.pre_invocation[0]"
note "Triggered by: require(role.hr) deny — Alice is an engineer, not HR"
note "Expected upstream: no inbound request (gateway short-circuited)"

ALICE=$(mint alice)
CLIENT=$(mint hr-copilot)

RESPONSE=$(call_resources_read "$ALICE" "$CLIENT" "hr://employees/compensation")
echo "$RESPONSE"

if echo "$RESPONSE" | grep -q 'pre_invocation\[0\]'; then
  echo
  note "Denied at pre_invocation[0] — require(role.hr) blocked Alice"
elif echo "$RESPONSE" | grep -q '"contents"'; then
  echo
  note "Resource returned — require(role.hr) did NOT deny Alice"
  regression "resource identity deny"
else
  echo
  note "ERROR: unexpected response — neither the deny nor the resource body"
  exit 1
fi
