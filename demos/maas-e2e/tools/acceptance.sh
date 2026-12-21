#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# The acceptance suite: runs the nine scenarios (the use-case flows) plus two
# extra gated checks (the offline config load, the forced-structure refusal)
# against the LIVE demo environment, and prints a PASS/FAIL/SKIP summary.
# Exit is non-zero if any check FAILs.
#
#   tools/acceptance.sh                     full run (expect ~20-30 min: the
#                                           rate-limit scenario alone waits out
#                                           several 60s windows)
#   ONLY="01 07" tools/acceptance.sh        a subset; every check is self-contained
#   ONLY="10 11" tools/acceptance.sh        just the two offline checks
#
# Numbering: AC-01..AC-09 are the scenarios in scenarios/, AC-10 the offline
# load of the shipped config pair, AC-11 the no-publisher refusal (pipeline
# validation demands exactly one RouteDecision publisher ahead of the binder).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/lib/env.sh"
export KIND_EXPERIMENTAL_PROVIDER=podman

# ---------------------------------------------------------------- helpers ----
declare -a IDS=() STATUSES=() REASONS=()
NOTE() { printf '  %s\n' "$*"; }
record() { IDS+=("$1"); STATUSES+=("$2"); REASONS+=("$3"); printf '%s %-6s %s: %s\n' "$2" "AC-$1" "$(date +%H:%M:%S)" "$(head -c 100 <<<"$3")…"; }
pass() { record "$1" PASS "$2"; }
fail() { record "$1" FAIL "$2"; }
skip() { record "$1" SKIP "$2"; }
code()  { QUIET=1 TIMEOUT="${TIMEOUT:-120}" "$HERE/call.sh" "$@" 2>/dev/null | tail -1 || true; }

# ===============================================================================
# Preflight
# ===============================================================================
preflight() {
  echo "== preflight =="
  $K get nodes >/dev/null 2>&1 || { echo "cluster $CLUSTER unreachable" >&2; exit 2; }
  local sum deployed
  sum=$(cat "$DEMO_DIR/config/ppe.yaml" "$DEMO_DIR/config/praxis.yaml" | shasum | cut -c1-16)
  deployed=$($K -n ppe get deploy ppegw -o jsonpath='{.spec.template.metadata.annotations.demo/config-checksum}' 2>/dev/null)
  if [ "$deployed" != "$sum" ]; then
    echo "PREFLIGHT FAIL: the gateway is not serving the shipped config pair." >&2
    echo "  deployed checksum : $deployed" >&2
    echo "  expected          : $sum  (config/ppe.yaml + config/praxis.yaml)" >&2
    echo "  deploy with: tools/redeploy.sh" >&2
    exit 2
  fi
  [ "$(code maas-api)" = 200 ]  || { echo "mock-maas down" >&2; exit 2; }
  [ "$(code mock-model)" = 200 ] || { echo "mock-model down" >&2; exit 2; }
  [ "$(code keyed-ollama --path /debug/last)" = 200 ] || { echo "keyed-ollama proxy down" >&2; exit 2; }
  [ "$(code gateway --none)" = 401 ] || { echo "gateway misbehaving (no-cred whoami != 401)" >&2; exit 2; }
  echo "  gateway serving the shipped pair (checksum $sum); mocks healthy"
  echo
}

# ===============================================================================
# AC-10: the shipped config pair loads offline
# ===============================================================================
ac10() {
  local out rc
  out=$("$HERE/try-policy.sh" "$DEMO_DIR/config/ppe.yaml" "$DEMO_DIR/config/praxis.yaml" 2>&1); rc=$?
  if [ "$rc" = 0 ]; then
    pass 10 "config/ppe.yaml + config/praxis.yaml construct cleanly offline (praxis-ai --validate exit 0: the group, the two-rows-one-reference mapping, all three llm: routes and both in-process limiters register)"
  else
    fail 10 "the offline load failed (exit $rc): $(tail -2 <<<"$out" | tr '\n' ' ')"
  fi
}

# ===============================================================================
# AC-11: the forced-structure refusal (no publisher ahead of the binder)
# ===============================================================================
ac11() {
  command -v yq >/dev/null || { skip 11 "yq not installed (needed to render the no-publisher variant of the host config)"; return; }
  local variant out rc err
  variant="$WORK/no-publisher.yaml"
  yq '(.filter_chains[] | select(.name == "main") | .filters) |= map(select(.filter != "intelligent_route"))' \
    "$DEMO_DIR/config/praxis.yaml" > "$variant"
  out=$("$HERE/try-policy.sh" "$DEMO_DIR/config/ppe.yaml" "$variant" 2>&1); rc=$?
  err=$(grep -o "filter 'policy' binds a routed credential, but no filter in this pipeline publishes a route decision; add a router that does, or remove the credential block" <<<"$out" | head -1)
  if [ "$rc" != 0 ] && [ -n "$err" ]; then
    pass 11 "removing the publisher refuses the load verbatim (pipeline validation demands exactly one RouteDecision publisher ahead of the binder) — the chain's structure is forced, not conventional"
  else
    fail 11 "expected the no-publisher refusal (exit $rc): $(tail -2 <<<"$out" | tr '\n' ' ')"
  fi
}

# ===============================================================================
# Scenarios
# ===============================================================================
run_scenario() { # num
  local num="$1" script rc
  script="$(echo "$DEMO_DIR/scenarios/$num"-*.sh)"
  [ -f "$script" ] || { fail "$num" "no scenario $num"; return; }
  printf '\n\033[1;36m━━━ scenario %s ━━━\033[0m\n' "$(basename "$script" .sh)"
  if bash "$script"; then
    pass "$num" "$(basename "$script" .sh) — every claim matched"
  else
    rc=$?
    fail "$num" "$(basename "$script" .sh) exited $rc (see the ✗ lines above)"
  fi
}

# ===============================================================================
# Main
# ===============================================================================
ALL_CHECKS="01 02 03 04 05 06 07 08 09 10 11"
SELECTED="${ONLY:-$ALL_CHECKS}"
echo "acceptance run — $(date -u +%Y-%m-%dT%H:%M:%SZ) — selected: $SELECTED"
echo
preflight
for num in $SELECTED; do
  case "$num" in
    01|02|03|04|05|06|07|08|09) run_scenario "$num";;
    10) ac10;;
    11) ac11;;
    # An unknown check must FAIL the run (not pass on the strength of the
    # checks that did run): record it so the summary exits nonzero.
    *) fail "$num" "unknown check '$num' (valid: 01-09, 10, 11)";;
  esac
done

echo
echo "================================= SUMMARY ================================="
if [ ${#IDS[@]} -gt 0 ]; then
  printf '%-6s %-5s %s\n' "AC" "VERD" "reason (truncated)"
  printf '%-6s %-5s %s\n' "-----" "-----" "------------------------------------------------------------------"
fi
fails=0; passes=0
for i in "${!IDS[@]}"; do
  printf '%-6s %-5s %s…\n' "AC-${IDS[$i]}" "${STATUSES[$i]}" "$(head -c 120 <<<"${REASONS[$i]}")"
  case "${STATUSES[$i]}" in PASS) passes=$((passes+1));; FAIL) fails=$((fails+1));; esac
done
echo "----------------------------------------------------------------------------"
echo "TOTAL: ${#IDS[@]} checks — $passes PASS / $fails FAIL"
if [ "$fails" -gt 0 ]; then
  echo "RESULT: FAIL ($fails check(s) failed — see the per-check lines above)"
  exit 1
fi
echo "RESULT: PASS"
exit 0
