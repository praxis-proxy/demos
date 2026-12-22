# shellcheck shell=bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Shared helpers, sourced by each scenario. Every `_check` prints the claim it
# tests with expected vs actual; the scenario exits non-zero if any claim
# failed. Requires the running demo environment (tools/up.sh).

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$DEMO_DIR/tools/lib/env.sh"

FAILED=0

step() { printf '\n\033[1m%s\033[0m\n' "$1"; }
NOTE() { printf '  %s\n' "$*"; }

_check() {
  if [ "$2" = "$3" ]; then
    printf '  \033[32m✓\033[0m %s\n' "$1"
  else
    printf '  \033[31m✗\033[0m %s: expected "%s", got "%s"\n' "$1" "$2" "$3"
    FAILED=1
  fi
}

finish() {
  echo
  if [ "$FAILED" = 0 ]; then echo "PASS $(basename "$0" .sh)"; else echo "FAIL $(basename "$0" .sh)" >&2; fi
  exit "$FAILED"
}

# ---- request helpers (all through tools/call.sh, i.e. the toolbox pod) ------

code()  { QUIET=1 TIMEOUT="${TIMEOUT:-120}" "$DEMO_DIR/tools/call.sh" "$@" 2>/dev/null | tail -1 || true; }
rawout(){ TIMEOUT="${TIMEOUT:-120}" "$DEMO_DIR/tools/call.sh" "$@" 2>&1 || true; }
hdrs()  { HEADERS=1 TIMEOUT="${TIMEOUT:-120}" "$DEMO_DIR/tools/call.sh" "$@" 2>&1 || true; }
hcode() { hdrs "$@" | head -1 | awk '{print $2}'; }
# last non-empty line of a headered response = the single-line JSON body
hbody() { hdrs "$@" | tr -d '\r' | awk 'NF {last=$0} END {print last}'; }
# the X-Policy-Violation header of a response, if present with the given code
hviol() { local pat="$1"; shift; hdrs "$@" | tr -d '\r' | grep -io "^x-policy-violation: $pat" | head -1 || true; }
# response body as JSON (skips call.sh's "HTTP NNN" line)
echojson() { rawout "$@" | tail -n +2; }
jqr() { jq -r "$1" 2>/dev/null || true; }

# ---- mock / keyed-proxy state ------------------------------------------------

reset_maas_counters() { QUIET=1 "$DEMO_DIR/tools/call.sh" maas-api --path /debug/reset --method POST >/dev/null 2>&1 || true; }
validate_hits() { echojson maas-api --path /debug/calls | jqr '.counts["/internal/v1/api-keys/validate"] // 0'; }
reset_mm_debug() { QUIET=1 "$DEMO_DIR/tools/call.sh" mock-model --path /debug/reset --method POST >/dev/null 2>&1 || true; }
mm_last() { echojson mock-model --path /debug/last | jqr '.requests[-1]'; }
reset_keyed_debug() { # via the port-forward (the toolbox path is blocked by the proxy's ingress policy)
  keyed_dbg >/dev/null 2>&1 || true  # ensure the forward is up first
  curl -s --max-time 2 -X POST "http://localhost:$KEYED_PF_PORT/debug/reset" >/dev/null 2>&1 || true; }
# The keyed proxy's /debug endpoints, read the sanctioned way: through the
# localhost port-forward (kubectl port-forward traffic enters from the node,
# which the ingress policies do not govern). The toolbox path is correctly
# BLOCKED by keyed-ollama-gateway-only — PPE is the sole pod-network path to
# the proxy — so pod-network readers must not be used here.
KEYED_PF_PORT=18088
keyed_dbg() { # /debug/last body; lazily reuses or starts the forward
  if ! curl -s --max-time 2 "http://localhost:$KEYED_PF_PORT/debug/last" >/dev/null 2>&1; then
    mkdir -p "$WORK"
    $K -n providers port-forward svc/keyed-ollama "$KEYED_PF_PORT:8080" >"$WORK/keyed-pf.log" 2>&1 &
    echo $! > "$WORK/keyed-pf.pid"; disown 2>/dev/null || true
    for i in $(seq 1 30); do
      curl -s --max-time 2 "http://localhost:$KEYED_PF_PORT/debug/last" >/dev/null 2>&1 && break
      kill -0 "$(cat "$WORK/keyed-pf.pid" 2>/dev/null)" 2>/dev/null || break
      sleep 0.2
    done
  fi
  curl -s --max-time 5 "http://localhost:$KEYED_PF_PORT/debug/last"
}
keyed_last() { keyed_dbg | jqr '.requests[-1]'; }
keyed_count() { keyed_dbg | jqr '.requests | length'; }

# a provider key's 10-char fingerprint (what /debug/last reports)
key_fp() { printf '%s' "$1" | shasum -a 256 | cut -c1-10; }
provider_key() { $K -n ppe get secret provider-credentials -o jsonpath="{.data.$1}" | base64 -d; }

# ---- gateway state -------------------------------------------------------------

gwlog() { $K -n ppe logs deploy/ppegw --tail=20000 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g'; }
# TokenReview callout lines: the resolver logs NEGATIVE reviews at DEBUG ("the
# API server did not authenticate the token"); a fallback to the kube branch
# for an API-key request would produce one. Successful reviews are silent —
# absence of new lines is the "callout log stays empty" property.
# Fail-closed: a failed log read returns 1 with no count — an unreadable log
# must not read as "zero TokenReview calls".
tr_count() {
  local out
  out="$($K -n ppe logs deploy/ppegw 2>/dev/null)" || return 1
  sed 's/\x1b\[[0-9;]*m//g' <<<"$out" | grep -c 'token_review' || true
}
# The before/after snapshot helper for the "TokenReview never ran" claims: a
# failed snapshot records a failed check (scenarios run without errexit, so
# the nonzero return alone would be silent) and yields a per-label marker, so
# two failed snapshots cannot pass an n0==n1 equality comparison.
tr_snap() { # label
  local out
  if out="$(tr_count)"; then
    printf '%s' "$out"
  else
    _check "the TokenReview log snapshot '$1' is readable" ok "kubectl logs failed"
    printf 'UNREADABLE(%s)' "$1"
  fi
}
# newest pod's start time — during a rollout the terminating old pod can sort
# first in `get pod` output, so `.items[0]` is not the pod under test.
pod_start_time() { $K -n ppe get pod -l app=ppegw -o json 2>/dev/null | jq -r '[.items[].status.startTime] | max // empty'; }

# ---- rate-limit window bookkeeping ----------------------------------------------

# wait_past SECONDS [timestamps...] — sleep until SECONDS past the newest
# timestamp (Limitador counters expire per-window from creation, so waiting
# past the newest tick empties the window). A scenario keeps its own mark
# arrays and passes their contents through a helper that prints them only
# when non-empty (bash 3.2: empty-array expansion is unsafe under `set -u`).
wait_past() {
  local want=$1; shift
  local newest=0 t
  for t in ${@+"$@"}; do [ "$t" -gt "$newest" ] && newest=$t; done
  local target=$((newest + want)) now; now=$(date +%s)
  if [ "$now" -lt "$target" ]; then
    NOTE "(sleeping $((target-now))s for a 60s rate-limit window to expire)"
    sleep $((target-now))
  fi
}
now_ts() { date +%s; }
