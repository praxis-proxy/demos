#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Rewrite the provider Secret (simulated rotation) and wait until the kubelet
# has projected it into the gateway pod.
#   tools/rotate-secret.sh [NEW_VALUE]                     rotate llama_default; default sk-mock-llama-default-<epoch>
#   KEY=llama_premium tools/rotate-secret.sh [NEW_VALUE]   rotate the gold tier's key
# Only the named key is rewritten (kubectl patch); the other key keeps its
# current value. The value is stored with NO trailing newline. The Secret
# volume is projected by the kubelet (typically 10-90 s); the gateway's `file`
# provider then picks it up on its next refresh (the policy filter's
# secrets.refresh_interval_secs / watch_files). No pod restart: compare the
# pod's start time before/after (printed).
# The pod is chosen only after `rollout status deploy/ppegw` succeeds: the one
# non-terminating, Ready pod (never list order). Exit codes: 0 = the new value
# is projected into that pod and it was not replaced; 1 = not projected within
# 180 s; 2 = no stable gateway pod, or the pod was deleted/replaced while
# waiting (the result is then unknown).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/lib/env.sh"
. "$HERE/lib/provider-secret.sh"
KEY="${KEY:-llama_default}"
case "$KEY" in
  llama_default)  PREFIX=sk-mock-llama-default;;
  llama_premium)  PREFIX=sk-mock-llama-premium;;
  *) echo "KEY must be llama_default or llama_premium" >&2; exit 2;;
esac
VAL="${1:-$PREFIX-$(date +%s)}"
# EXPECTED (optional): with it, the write is an atomic test-and-replace —
# the Secret must still hold EXPECTED or the patch fails (422) leaving the
# Secret untouched. Without it, the unconditional set (the staging path).
EXPECTED="${2:-}"
$K -n ppe rollout status deploy/ppegw --timeout=180s >/dev/null || { echo "gateway deployment is not stable" >&2; exit 2; }
pick_pod() { $K -n ppe get pod -l app=ppegw -o json | jq -r '[.items[] | select(.metadata.deletionTimestamp == null)
  | select(any(.status.conditions[]?; .type == "Ready" and .status == "True")) | .metadata.name] | if length == 1 then .[0] else empty end'; }
POD="$(pick_pod)"
[ -n "$POD" ] || { echo "no single Ready, non-terminating ppegw pod" >&2; exit 2; }
UID0="$($K -n ppe get pod "$POD" -o jsonpath='{.metadata.uid}')"
echo "rotating $KEY; pod $POD started $($K -n ppe get pod "$POD" -o jsonpath='{.status.startTime}')"
if [ -n "$EXPECTED" ]; then
  set_provider_secret_key "$KEY" "$VAL" "$EXPECTED" || { echo "the Secret no longer holds the expected value (an overlapping rotation owns it); nothing written" >&2; exit 3; }
else
  set_provider_secret_key "$KEY" "$VAL"
fi
CUR=""
for i in $(seq 1 60); do
  [ "$($K -n ppe get pod "$POD" -o jsonpath='{.metadata.uid}.{.metadata.deletionTimestamp}' 2>/dev/null)" = "$UID0." ] \
    || { echo "pod $POD was deleted or replaced while waiting; result unknown, re-run" >&2; exit 2; }
  CUR="$($K -n ppe exec "$POD" -- cat /run/secrets/ppe/$KEY 2>/dev/null || true)"
  [ "$CUR" = "$VAL" ] && { echo "projected after ~$((i*3))s: $VAL"; break; }; sleep 3
done
[ "$CUR" = "$VAL" ] || { echo "kubelet did not project the new value within 180 s" >&2; exit 1; }
[ "$($K -n ppe get pod "$POD" -o jsonpath='{.metadata.uid}' 2>/dev/null)" = "$UID0" ] || { echo "pod $POD was replaced; re-run" >&2; exit 2; }
echo "pod start time unchanged: $($K -n ppe get pod "$POD" -o jsonpath='{.status.startTime}')"
