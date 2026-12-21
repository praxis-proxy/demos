#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Key rotation without a restart: rewrite the provider Secret, wait for the
# kubelet to project it into the gateway pod (~70 s), and the NEXT bind
# carries the new value — the pod start time is unchanged. The keyed proxy
# accepts the previous value for a grace period, so the evidence is the
# fingerprint, not the verdict. Slow by design (~3-4 min).
set -uo pipefail
source "$(dirname "$0")/_lib.sh"

step "Baseline: carol's llama3.2 bind carries the current llama_default value"
pre_val="$(provider_key llama_default)"
fp_pre="$(key_fp "$pre_val")"
before="$(pod_start_time)"
reset_keyed_debug
c0="$(code gateway --carol --chat llama3.2 --max-tokens 16)"
[ "$c0" = 429 ] && { NOTE "(carol's request window was warm; waiting it out)"; wait_past 61 "$(now_ts)"; c0="$(code gateway --carol --chat llama3.2 --max-tokens 16)"; }
_check "the baseline chat -> 200" 200 "$c0"
seen="$(keyed_last | jqr '.credential_headers["x-api-key"].fingerprint // "ABSENT"')"
_check "the baseline fingerprint is the current llama_default value" "$fp_pre" "$seen"

step "Rotate llama_default (kubelet projection up to ~200 s; no pod restart)"
new_val="sk-mock-llama-default-rotated-$(date +%s)"
KEY=llama_default "$DEMO_DIR/tools/rotate-secret.sh" "$new_val"
rc=$?
_check "the rotate script exited 0 (projected into the SAME pod)" 0 "$rc"

step "The next bind carries the NEW value"
seen=""
for i in $(seq 1 40); do
  c="$(QUIET=1 "$DEMO_DIR/tools/call.sh" gateway --carol --chat llama3.2 --max-tokens 16 2>/dev/null | tail -1 || true)"
  [ "$c" = 200 ] || { sleep 3; continue; }
  seen="$(keyed_last | jqr '.credential_headers["x-api-key"].fingerprint // "ABSENT"')"
  [ "$seen" = "$(key_fp "$new_val")" ] && break
  seen=""
  sleep 3
done
after="$(pod_start_time)"
_check "the new fingerprint reached the bind (the file provider re-read the Secret volume)" "$(key_fp "$new_val")" "${seen:-<unchanged>}"
_check "no pod restart (start time unchanged)" "$before" "$after"

step "Restore the canonical value"
# Restoration is a checked outcome, not a footnote: if it fails to commit, the
# rotated value stays live (and the next run reads it as its baseline).
if KEY=llama_default "$DEMO_DIR/tools/rotate-secret.sh" "$pre_val" >/dev/null 2>&1; then
  NOTE "restored llama_default to $pre_val (the projection lands in the background; the next binds pick it up)"
else
  rc=$?
  _check "the canonical llama_default is restored (rotate-secret.sh)" 0 "$rc"
  NOTE "the cluster keeps the ROTATED llama_default; re-run the restoration before the next run"
fi

finish
