#!/usr/bin/env bash
# Clean, rebuild and verify the policy-engine demo (prompt + resource scenarios).
#
# Usage:
#   ./clean-and-verify-demo.sh              # ask before cleaning, then everything
#   ./clean-and-verify-demo.sh --no-clean   # skip the clean step (keep images/target)
#   ./clean-and-verify-demo.sh --pause      # wait for Enter after each step
#
# Each step prints PASS or FAIL. The script stops at the first failing STEP
# (clean/build/start). Scenario failures are collected and shown at the end.

set -u
DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"   # the folder this script lives in
LOG_DIR="/tmp/ppe-demo-logs"
DO_CLEAN=1
PAUSE=0
for a in "$@"; do
  case "$a" in
    --no-clean) DO_CLEAN=0 ;;
    --pause) PAUSE=1 ;;
    *) echo "unknown option: $a"; exit 2 ;;
  esac
done

cd "$DEMO_DIR" || { echo "cannot cd to $DEMO_DIR"; exit 2; }
mkdir -p "$LOG_DIR"; rm -f "$LOG_DIR"/*.log

PASS=0; FAIL=0; FAILED=()
ok()   { echo "  PASS  $*"; PASS=$((PASS+1)); }
bad()  { echo "  FAIL  $*"; FAIL=$((FAIL+1)); FAILED+=("$*"); }
step() { echo; echo "== $*"; }
pause() { [ "$PAUSE" = 1 ] && read -r -p "  [Enter to continue] " _; return 0; }
die()  { echo "  FATAL $*"; exit 1; }

# ---------------------------------------------------------------- 1. clean
if [ "$DO_CLEAN" = 1 ]; then
  step "1. Clean (stops gateway, removes containers, volumes, built images, gateway/target)"
  read -r -p "  This deletes Docker data and gateway/target. Continue? [y/N] " yn
  [ "$yn" = "y" ] || die "cancelled"

  pkill -f policy-engine-gateway 2>/dev/null
  docker compose down -v --rmi local --remove-orphans >"$LOG_DIR/clean.log" 2>&1 \
    && ok "docker compose down -v --rmi local" || bad "docker compose down failed (see $LOG_DIR/clean.log)"
  rm -rf gateway/target

  [ -z "$(docker ps -aq --filter name=policy-demo)" ] \
    && ok "no policy-demo containers left" || bad "policy-demo containers still exist"
  [ ! -d gateway/target ] && ok "gateway/target removed" || bad "gateway/target still exists"
  lsof -i :8090 >/dev/null 2>&1 && bad "port 8090 still in use" || ok "port 8090 is free"
  pause
fi

# ---------------------------------------------------------------- 2. build
step "2. Build gateway (local praxis + policy + ai)"
if GATEWAY_PROFILE=debug ./build-gateway.sh >"$LOG_DIR/build.log" 2>&1; then
  ok "build-gateway.sh finished"
else
  tail -15 "$LOG_DIR/build.log"; die "build failed (see $LOG_DIR/build.log)"
fi
BIN="$PWD/gateway/target/debug/policy-engine-gateway"
[ -x "$BIN" ] && ok "binary exists: $BIN" || die "binary missing"
if (cd gateway && cargo tree --prefix none 2>/dev/null | grep -E "^praxis-(policy|proxy)" | sort -u \
      | grep -v -E "\(/.*(\.policy|\.praxis|/gateway/plugins)/" | grep -q .); then
  bad "some praxis/policy crates are NOT from local .policy/.praxis (check cargo tree)"
else
  ok "praxis/policy crates all come from local .policy/.praxis"
fi
pause

# ---------------------------------------------------------------- 3. start
step "3. Start containers + gateway (restart.sh runs smoke test 01)"
GATEWAY_BIN="$BIN" ./restart.sh >"$LOG_DIR/restart.log" 2>&1
grep -q "gateway up" "$LOG_DIR/restart.log" && ok "gateway up" || { tail -15 "$LOG_DIR/restart.log"; die "gateway did not start"; }
grep -q "returned 200 OK" "$LOG_DIR/restart.log" && ok "smoke test 01: Bob got 200 OK" || bad "smoke test 01 did not return 200 OK"
for c in policy-demo-keycloak policy-demo-hr-mcp policy-demo-valkey; do
  [ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" = "true" ] \
    && ok "container running: $c" || bad "container NOT running: $c"
done
lsof -i :8090 >/dev/null 2>&1 && ok "gateway listening on :8090" || bad "nothing on :8090"
grep -E "ERROR|fatal" gateway.log >/dev/null 2>&1 && bad "ERROR/fatal in gateway.log at startup" || ok "no ERROR/fatal in gateway.log"
pause

# ---------------------------------------------------------------- 4. scenarios
GWLOG="$(readlink -f gateway.log 2>/dev/null || echo gateway.log)"
deny_count() { local n; n=$(grep -c "request body rejected by filter" "$GWLOG" 2>/dev/null); echo "${n:-0}"; }

# show <source-label>: read lines on stdin, print up to 2 of them as evidence
# (colour codes removed, indentation trimmed, cut to 200 chars).
show() {
  head -n 2 | sed -E $'s/\x1b\\[[0-9;]*m//g; s/^[[:space:]]+//' | cut -c1-200 | sed "s|^|        ↳ $1: |"
}
# Gateway lines written since line $1 that record a policy deny, reduced to
# "<timestamp> request body rejected by filter ... status=NNN".
gw_denies_since() {
  tail -n +"$(($1 + 1))" "$GWLOG" | sed -E $'s/\x1b\\[[0-9;]*m//g' | grep "request body rejected by filter" \
    | sed -E 's/^([^ ]+) .*(request body rejected by filter.*)$/\1 \2/'
}

# run_scenario <file> <expect-denies:0|1> <pattern-that-must-appear>... ; prefix "!" = must NOT appear
run_scenario() {
  local file="$1" denies="$2"; shift 2
  local name; name="$(basename "$file" .sh)"
  local out="$LOG_DIR/$name.log"
  local before; before=$(deny_count)
  GW_BEFORE=$(wc -l < "$GWLOG" | tr -d ' ')   # gateway.log lines before this scenario
  HR_BEFORE=$(docker compose logs hr-mcp 2>&1 | wc -l | tr -d ' ')  # hr-mcp lines before this scenario
  echo; echo "-- $name"
  docker compose exec -T valkey valkey-cli flushall >/dev/null 2>&1   # clean session labels
  AUTO_APPROVE=1 "./$file" >"$out" 2>&1 </dev/null; local rc=$?
  [ $rc -eq 0 ] && ok "$name exit code 0" || bad "$name exit code $rc (see $out)"
  grep -q "REGRESSION" "$out" && bad "$name printed [REGRESSION]" || ok "$name no REGRESSION"
  local p
  for p in "$@"; do
    if [ "${p:0:1}" = "!" ]; then
      if grep -qF -- "${p:1}" "$out"; then
        bad "$name output should NOT contain: ${p:1}"; grep -F -m1 -- "${p:1}" "$out" | show "scenario log"
      else
        ok "$name output lacks: ${p:1}"; echo "        ↳ scenario log: no line contains it ($out)"
      fi
    else
      if grep -qF -- "$p" "$out"; then
        ok "$name output has: $p"; grep -F -m1 -- "$p" "$out" | show "scenario log"
      else
        bad "$name output missing: $p"
      fi
    fi
  done
  local after; after=$(deny_count)
  if [ "$denies" = 1 ]; then
    if [ "$after" -gt "$before" ]; then
      ok "$name gateway.log: policy deny logged"; gw_denies_since "$GW_BEFORE" | show "gateway.log"
    else
      bad "$name gateway.log: no deny logged"
    fi
  else
    if [ "$after" -eq "$before" ]; then
      ok "$name gateway.log: no deny (expected)"; echo "        ↳ gateway.log: no new 'rejected by filter' lines"
    else
      bad "$name gateway.log: unexpected deny"; gw_denies_since "$GW_BEFORE" | show "gateway.log"
    fi
  fi
  pause
}

# hr-mcp lines written after the last scenario started (line-count based, so a
# request from the previous scenario in the same second cannot leak in).
hr_since() { docker compose logs hr-mcp 2>&1 | tail -n +"$((HR_BEFORE + 1))"; }

# Labels on the session left in Valkey (sorted, space-separated). The script
# clears Valkey before each scenario, so exactly one taint key should exist.
valkey_labels() {
  local keys; keys=$(docker compose exec -T valkey valkey-cli --scan --pattern 'taint:v1:*' 2>/dev/null | tr -d '\r' | sort)
  if [ "$(echo "$keys" | grep -c .)" -ne 1 ]; then echo "ERROR expected 1 session key, found: ${keys:-none}"; return 1; fi
  docker compose exec -T valkey valkey-cli smembers "$keys" 2>/dev/null | tr -d '\r' | sort | paste -sd' ' -
}

step "4. Prompt and resource scenarios"

run_scenario scenarios/15-prompt-allow.sh 0 "200 OK" "Summarize the following compensation report" "![REDACTED]"
if hr_since | grep -q "prompt  *= summarize-report"; then
  ok "15 hr-mcp received the request"; hr_since | grep -m1 "prompt  *= summarize-report" | show "hr-mcp"
else
  bad "15 hr-mcp saw no prompts/get request"
fi

run_scenario scenarios/16-prompt-deny.sh 1 "X-Policy-Violation: routes.prompt:summarize-report.pre_invocation[0]"
if hr_since | grep -q "summarize"; then
  bad "16 hr-mcp received a denied request"; hr_since | grep -m2 "summarize" | show "hr-mcp"
else
  ok "16 hr-mcp did not receive the denied request"; echo "        ↳ hr-mcp: 0 new lines mention summarize-report during this scenario"
fi

run_scenario scenarios/17-resource-allow.sh 0 "200 OK" "123-45-6789" "![REDACTED]"

run_scenario scenarios/18-resource-redact.sh 0 '"text": "[REDACTED]"'
if hr_since | grep -q "123-45-6789"; then
  ok "18 hr-mcp still held the real SSN (gateway did the redaction)"; hr_since | grep -m1 "123-45-6789" | show "hr-mcp"
else
  bad "18 hr-mcp log has no SSN to compare"
fi

run_scenario scenarios/19-prompt-redact.sh 0 '"text": "[REDACTED]"' "123-45-6789"

run_scenario scenarios/20-resource-taint-tool-deny.sh 1 "session_tainted_secret" "200"
grep -m1 "external email blocked" "$LOG_DIR/20-resource-taint-tool-deny.log" | show "send_email response"

run_scenario scenarios/21-prompt-arg-redact.sh 0 "Upstream saw args.ssn = '[REDACTED]'"
if hr_since | grep -q "999-88-7777"; then
  bad "21 hr-mcp received the raw SSN 999-88-7777"; hr_since | grep -m1 "999-88-7777" | show "hr-mcp"
else
  ok "21 hr-mcp never saw 999-88-7777"
  hr_since | grep -m1 "arguments" | show "hr-mcp"
  echo "        ↳ hr-mcp: no new line contains 999-88-7777"
fi

run_scenario scenarios/22-resource-post-taint.sh 1 "Session labels in Valkey: pii_resource" "session_tainted_secret"
grep -m1 "external email blocked" "$LOG_DIR/22-resource-post-taint.log" | show "send_email response"

run_scenario scenarios/23-prompt-post-taint.sh 1 "session_tainted_pii_prompt"
grep -m1 "external email blocked" "$LOG_DIR/23-prompt-post-taint.log" | show "send_email response"

run_scenario scenarios/24-tool-post-taint.sh 1 "session_tainted_secret"
grep -m1 "external email blocked" "$LOG_DIR/24-tool-post-taint.log" | show "send_email response"
# The deny always says 'secret' (checked first), so read the labels from Valkey to prove pii_tool.
labels=$(valkey_labels)
if echo " $labels " | grep -q ' pii_tool ' && echo " $labels " | grep -q ' secret '; then
  ok "24 Valkey session labels include pii_tool and secret"
else
  bad "24 Valkey session labels missing pii_tool or secret"
fi
echo "        ↳ valkey: session labels: $labels"

run_scenario scenarios/25-resource-uri-deny.sh 1 "pre_invocation[0]" "resource_uri_blocked"

run_scenario scenarios/26-prompt-taint-tool-deny.sh 1 "session_tainted_pii_prompt" "Email sent — clean session"
grep -m1 "external email blocked" "$LOG_DIR/26-prompt-taint-tool-deny.log" | show "send_email response"

run_scenario scenarios/27-prompt-arg-deny.sh 1 "pre_invocation[0]" "prompt_arg_blocked"

run_scenario scenarios/28-resource-deny.sh 1 "pre_invocation[0]"

# ---------------------------------------------------------------- 5. PDP parity (Cedar + CEL)
# Restart the gateway with each alternate PDP and run a representative subset.
# The containers stay up — only the gateway process is replaced.

restart_gateway() {
  local config="$1"
  pkill -f policy-engine-gateway 2>/dev/null; sleep 2
  nohup "$BIN" -c "$config" >"$GWLOG" 2>&1 & disown
  local i
  for i in $(seq 1 15); do lsof -i :8090 >/dev/null 2>&1 && break; sleep 1; done
  if lsof -i :8090 >/dev/null 2>&1; then
    ok "gateway restarted with $config"
  else
    bad "gateway did not start with $config"; return 1
  fi
}

PDP_SCENARIOS=(
  "scenarios/15-prompt-allow.sh       0 200 OK"
  "scenarios/16-prompt-deny.sh        1 pre_invocation[0]"
  "scenarios/17-resource-allow.sh     0 200 OK"
  "scenarios/18-resource-redact.sh    0 REDACTED"
  "scenarios/19-prompt-redact.sh      0 REDACTED 123-45-6789"
  "scenarios/20-resource-taint-tool-deny.sh 1 session_tainted_secret"
  "scenarios/21-prompt-arg-redact.sh  0 REDACTED"
  "scenarios/22-resource-post-taint.sh 1 session_tainted"
  "scenarios/23-prompt-post-taint.sh  1 session_tainted_pii_prompt"
  "scenarios/24-tool-post-taint.sh    1 session_tainted_secret"
  "scenarios/25-resource-uri-deny.sh  1 resource_uri_blocked"
  "scenarios/26-prompt-taint-tool-deny.sh 1 session_tainted_pii_prompt"
  "scenarios/27-prompt-arg-deny.sh    1 prompt_arg_blocked"
  "scenarios/28-resource-deny.sh      1 pre_invocation[0]"
)

for pdp_config in praxis.yaml praxis-cel.yaml; do
  step "5. PDP parity: $pdp_config"
  restart_gateway "$pdp_config" || continue
  GWLOG="$(readlink -f gateway.log 2>/dev/null || echo gateway.log)"
  for entry in "${PDP_SCENARIOS[@]}"; do
    # split entry into: file denies patterns...
    read -r file denies rest <<< "$entry"
    run_scenario "$file" "$denies" $rest
  done
  pause
done

# Restart back to OPA for final checks
restart_gateway praxis-opa.yaml

# ---------------------------------------------------------------- 6. summary
step "6. Final checks"
grep -E "ERROR|fatal" gateway.log >/dev/null 2>&1 \
  && bad "ERROR/fatal found in gateway.log (grep -E 'ERROR|fatal' gateway.log)" || ok "no ERROR/fatal in gateway.log"

echo; echo "=============================="
echo "PASS: $PASS   FAIL: $FAIL"
if [ "$FAIL" -gt 0 ]; then
  echo "Failed checks:"; printf '  - %s\n' "${FAILED[@]}"
  echo "Per-scenario output: $LOG_DIR/<scenario>.log"
  exit 1
fi
echo "All checks passed."
