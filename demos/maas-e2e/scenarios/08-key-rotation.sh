#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Key rotation without a restart: rewrite the provider Secret, wait for the
# kubelet to project it into the gateway pod (~70 s), and the NEXT bind
# carries the new value — the pod start time is unchanged. The keyed proxy
# accepts the previous value for a grace period, so the evidence is the
# fingerprint, not the verdict. Slow by design (~3-4 min).
# The restore is OWNERSHIP-AWARE: the baseline is durably recorded (work/)
# BEFORE the forward write, so a run interrupted after that write can be
# recovered on the next start, and the canonical value is written back ONLY
# while the Secret still holds this scenario's own rotated value — a
# concurrent operator rotation is never clobbered. A restore whose outcome
# cannot be confirmed reports exactly that and asserts nothing about which
# value the Secret holds.
set -uo pipefail
source "$(dirname "$0")/_lib.sh"

# Bound to THIS cluster (a second Kind cluster from the same checkout keeps
# its own record; one checkout-wide file would misread the other cluster's
# temporary key as a competing rotation and discard it).
STATE="$WORK/key-rotation.state.$CLUSTER.json"
RESTORE_LOG="$WORK/key-rotation-restore.log"

# A leftover $STATE means a prior run died between its forward write and its
# confirmed restore. The recorded baseline is authoritative — the Secret alone
# can no longer be trusted to hold the canonical value.
if [ -f "$STATE" ]; then
  step "Recover an interrupted prior run"
  base="$(jq -r '.baseline // empty' "$STATE" 2>/dev/null)"
  rot="$(jq -r '.rotated // empty' "$STATE" 2>/dev/null)"
  cur="$(provider_key llama_default)"
  if [ -z "$base" ] || [ -z "$rot" ] || [ -z "$cur" ]; then
    _check "the recovery record matches a readable Secret" "readable" "unreadable or corrupt (record kept)"
    NOTE "the record stays in $STATE; re-run the scenario when the cluster is up (it recovers)"
    finish
  fi
  if [ "$cur" = "$rot" ]; then
    # Still the interrupted run's own rotated value: safe to restore —
    # atomically, expected=$rot, so the read-to-write window is closed too.
    KEY=llama_default "$DEMO_DIR/tools/rotate-secret.sh" "$base" "$rot" >"$RESTORE_LOG" 2>&1
    rc=$?
    if [ "$rc" = 0 ]; then
      rm -f "$STATE"
      NOTE "an interrupted prior run left its rotation in place; restored the recorded baseline"
      NOTE "(the projection lands in the background; the next binds pick it up)"
    else
      sed 's/^/  /' "$RESTORE_LOG" >&2
      _check "recovery of the interrupted run is confirmed" "confirmed" "unconfirmed (rotate-secret.sh exit $rc)"
      NOTE "restoration or projection could not be confirmed; which value the Secret holds is not asserted"
      NOTE "the record stays in $STATE — re-run the scenario (it recovers) or restore manually"
      finish
    fi
  else
    NOTE "an interrupted prior run left $STATE, but the Secret does not match that run's"
    NOTE "recorded rotation (llama_default now $(key_fp "$cur"); recorded $(key_fp "$rot"));"
    NOTE "the Secret is left untouched — an overlapping rotation owns the value"
    rm -f "$STATE"
  fi
fi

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
# Durable record BEFORE the forward write: an interrupted run must leave the
# baseline recoverable, because from that point the Secret may hold the
# interrupted run's rotated value. The rotation REFUSES to start unless the
# record committed — an unrecorded rotation would be unrecoverable.
if ! jq -n --arg baseline "$pre_val" --arg rotated "$new_val" \
  '{key: "llama_default", baseline: $baseline, rotated: $rotated}' > "$STATE" 2>/dev/null; then
  _check "the recovery record committed before rotating" "committed" "write failed ($STATE)"
  finish
fi
# Expected=$pre_val: an atomic test-and-replace — an operator rotation since
# the baseline read makes the patch fail (Secret untouched), closing the
# read-to-write window, and the stale record is discarded with a report.
if ! KEY=llama_default "$DEMO_DIR/tools/rotate-secret.sh" "$new_val" "$pre_val"; then
  cur="$(provider_key llama_default)"
  NOTE "llama_default no longer holds the baseline (now $(key_fp "${cur:-<unreadable>}"),"
  NOTE "expected $(key_fp "$pre_val")); the Secret is left untouched — an overlapping rotation owns it"
  rm -f "$STATE"
  _check "the rotation applied to this scenario's own baseline" "applied" "refused"
  finish
fi
_check "the rotate script exited 0 (projected into the SAME pod)" 0 "$?"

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
# Ownership-aware: restore ONLY while the Secret still holds this scenario's
# own rotated value. An unconfirmed restore (the patch may land while the
# projection check fails) reports exactly that and asserts nothing about
# which value remains; the record stays for the next run's recovery.
cur="$(provider_key llama_default)"
if [ -z "$cur" ]; then
  _check "llama_default is readable at restore time" "readable" "unreadable"
  NOTE "restoration or projection could not be confirmed; which value the Secret holds is not asserted"
  NOTE "the record stays in $STATE — re-run the scenario (it recovers) or restore manually"
elif [ "$cur" != "$new_val" ]; then
  NOTE "llama_default no longer holds this run's rotated value (now $(key_fp "$cur"),"
  NOTE "expected $(key_fp "$new_val")); the Secret is left untouched — an overlapping rotation owns it"
  rm -f "$STATE"
else
  # Atomically, expected=$new_val: only this run's own rotated value is
  # replaced — the read above and this write cannot be split by a racing
  # rotation (a mismatch fails the patch, Secret untouched, record kept).
  KEY=llama_default "$DEMO_DIR/tools/rotate-secret.sh" "$pre_val" "$new_val" >"$RESTORE_LOG" 2>&1
  rc=$?
  if [ "$rc" = 0 ]; then
    rm -f "$STATE"
    NOTE "restored llama_default to $pre_val (the projection lands in the background; the next binds pick it up)"
  else
    sed 's/^/  /' "$RESTORE_LOG" >&2
    _check "the canonical llama_default's restoration or projection is confirmed" "confirmed" "unconfirmed (rotate-secret.sh exit $rc)"
    NOTE "restoration or projection could not be confirmed; which value the Secret holds is not asserted"
    NOTE "the record stays in $STATE — re-run the scenario (it recovers) or restore manually"
  fi
fi

finish
