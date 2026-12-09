#!/usr/bin/env bash
# Pre-fetch field rule on a prompt route: deny on args.employee_id.
#
# The summarize-report route has:
#   pre_invocation:
#     require(role.hr)                                        — reads identity
#     args.employee_id == 'EMP-RESTRICTED': deny(...,
#                                   'prompt_arg_blocked')     — reads the request
#
# Two steps:
#   S1 (control): Alice (engineer) calls the prompt with EMP-RESTRICTED.
#       Denied by require(role.hr) at pre_invocation[0]. Proves the route
#       matched and its pre-fetch handler ran — so S2's outcome is not
#       "the route never fired".
#   S2: Bob (HR) calls the prompt with EMP-RESTRICTED. require(role.hr)
#       passes, so the args.employee_id rule is next. Expected: denied
#       with prompt_arg_blocked.
#
# This is the prompt equivalent of scenario 25 (resource URI deny).
# PPE v0.8.0 projects the PromptRequest arguments as args, so a rule
# can read them as values.

set -euo pipefail
source "$(dirname "$0")/_lib.sh"

ARGS='{"employee_id":"EMP-RESTRICTED"}'
CLIENT=$(mint hr-copilot)

# ── S1: control — route matches, identity gate fires ─────────────

step "S1 · Alice (engineer) → prompts/get(summarize-report, EMP-RESTRICTED)  [control]"
note "Expected: HTTP 200 + JSON-RPC error -32001, violation=routes.prompt:summarize-report.pre_invocation[0]"
note "Proves the route matched and its pre-fetch rules run"

ALICE=$(mint alice)
CONTROL=$(call_prompts_get "$ALICE" "$CLIENT" "summarize-report" "$ARGS")
echo "$CONTROL"

if ! echo "$CONTROL" | grep -q 'pre_invocation\[0\]'; then
  echo
  note "ERROR: control did not deny at pre_invocation[0] — the route did not run as expected"
  exit 1
fi

# ── S2: args.employee_id deny ────────────────────────────────────

step "S2 · Bob (HR) → prompts/get(summarize-report, EMP-RESTRICTED)"
note "Expected: HTTP 200 + JSON-RPC error -32001, violation=prompt_arg_blocked"
note "Rule: args.employee_id == 'EMP-RESTRICTED': deny(..., 'prompt_arg_blocked')"

BOB=$(mint bob)
RESPONSE=$(call_prompts_get "$BOB" "$CLIENT" "summarize-report" "$ARGS")
echo "$RESPONSE"

if echo "$RESPONSE" | grep -q 'prompt_arg_blocked'; then
  echo
  note "Denied by prompt_arg_blocked — args.employee_id is projected on prompt pre-fetch"
elif echo "$RESPONSE" | grep -q '"messages"'; then
  echo
  note "Prompt returned — the args.employee_id rule did not match"
  regression "prompt pre-fetch args projection"
else
  echo
  note "ERROR: unexpected response — neither the arg deny nor the prompt body"
  exit 1
fi
