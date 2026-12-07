#!/usr/bin/env bash
# Cross-primitive taint: fetching a prompt taints the session, then
# a tool call in the same session is denied by the taint label.
#
# Three steps with a shared SESSION_ID:
#   S1: Bob fetches prompts/get(summarize-report) (succeeds, taints session
#       with pii_prompt via post_invocation)
#   S2: Bob calls send_email in the SAME session (denied — session_tainted_pii_prompt)
#   S3: Bob calls send_email with a DIFFERENT session (allowed — clean session)
#
# This is the prompt equivalent of scenario 20 (resource → tool deny).
# Scenario 23 proved the pii_prompt label is set; this scenario proves the
# full chain end-to-end: prompt taint → tool deny.
#
# Unlike scenario 20, there is no pre-phase taint on the prompt route, so
# the deny can ONLY come from the post-phase pii_prompt label. This makes
# the assertions unambiguous.

set -euo pipefail
source "$(dirname "$0")/_lib.sh"

BOB=$(mint bob)
CLIENT=$(mint hr-copilot)
TAINT_SESSION="taint-prompt-$$-$RANDOM"
CLEAN_SESSION="clean-prompt-$$-$RANDOM"

# ── S1: Fetch prompt (taints session via post_invocation) ────────

step "S1 · Bob → prompts/get(summarize-report) (taints the session)"
note "Session: $TAINT_SESSION"
note "Expected: 200 OK — require(role.hr) passes, prompt returned"
note "post_invocation: result != '': taint(pii_prompt, session) fires"

SESSION_ID="$TAINT_SESSION" call_prompts_get "$BOB" "$CLIENT" "summarize-report" '{"employee_id":"EMP-001234","include_ssn":true}'

# ── S2: Send email, SAME session (should be denied) ─────────────

step "S2 · Bob → send_email (SAME session as S1, clean body)"
note "Session: $TAINT_SESSION (now carries label \"pii_prompt\" from S1)"
note "Expected: HTTP 200 + JSON-RPC error -32001, violation=session_tainted_pii_prompt"
note "This is cross-primitive data-flow control: fetch prompt → can't email out"

RESPONSE=$(SESSION_ID="$TAINT_SESSION" call_send_email "$BOB" "$CLIENT")
echo "$RESPONSE"

if echo "$RESPONSE" | grep -q 'session_tainted_pii_prompt'; then
  echo
  note "Denied by pii_prompt — prompt taint blocks tool call in the same session"
elif echo "$RESPONSE" | grep -q 'status.*sent'; then
  echo
  note "Email sent — the prompt taint did not block the tool call"
  regression "prompt cross-primitive taint → tool deny"
else
  echo
  note "ERROR: unexpected response — neither the pii_prompt deny nor a sent email"
  exit 1
fi

# ── S3: Send email, DIFFERENT session (should be allowed) ────────

step "S3 · Bob → send_email (different session, clean body)"
note "Session: $CLEAN_SESSION (never touched prompt data)"
note "Expected: 200 OK — different session, no taint"

RESPONSE=$(SESSION_ID="$CLEAN_SESSION" call_send_email "$BOB" "$CLIENT")
echo "$RESPONSE"

if echo "$RESPONSE" | grep -q 'status.*sent'; then
  echo
  note "Email sent — clean session is not affected by prompt taint"
elif echo "$RESPONSE" | grep -q 'session_tainted'; then
  echo
  note "ERROR: clean session was denied — taint leaked across sessions"
  regression "prompt taint session isolation"
else
  echo
  note "ERROR: unexpected response"
  exit 1
fi
