#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# (Re)build the gateway image (optional) and (re)deploy the PPE policy
# document + the praxis-ai host config. The one-command swap of the demo's
# config pair.
#
#   tools/redeploy.sh                          build maas-e2e-gateway and deploy the
#                                               maintained pair config/ppe.yaml + config/praxis.yaml
#   SKIP_BUILD=1 tools/redeploy.sh             reuse the last built image
#   POLICY_FILE=<file> HOST_CONFIG_FILE=<file> tools/redeploy.sh
#   EXTRA_POLICY_FILES="a.yaml b.yaml" ...     also mount more policy documents (not loaded
#                                               unless the host config's config_path names them)
#   APPLY_MANIFESTS=0|1|auto (default auto)    apply config/manifests/ first (files without a
#                                               top-level `kind:` are skipped)
#   MANIFESTS_DIR=<dir>                        another manifests directory
#   SKIP_KEYCLOAK=1                            skip keycloak.yaml in the sweep (up.sh passes
#                                               its own SKIP_KEYCLOAK through, so the sweep
#                                               cannot re-apply what up.sh skipped)
#
# Wiring (what the deployed files must assume):
#   host config  -> ConfigMap ppe/ppegw-host-config, mounted at /etc/praxis/config.yaml
#   policy files -> ConfigMap ppe/ppegw-policy, mounted read-only at /etc/praxis/policy/: POLICY_FILE
#                   appears BOTH as policy.yaml and under its own basename (so the host config's
#                   config_path: /etc/praxis/policy/policy.yaml always works); EXTRA_POLICY_FILES
#                   appear under their basenames only
#   provider keys-> Secret ppe/provider-credentials, keys llama_default + llama_premium, staged
#                   BEFORE every rollout (the policy engine resolves declared secrets at load, so
#                   a missing key fails the load); see tools/rotate-secret.sh
#   env          -> SSL_CERT_FILE = the cluster CA (TokenReview), RUST_LOG, SA ppe-reviewer
#                   (system:auth-delegator)
# The policy is read once at filter construction, so every config change rolls
# the pod (image tag + config checksum live in the pod template: exactly one
# rollout per change). A bad config fails the rollout; the log tail is printed.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/lib/env.sh"
IMAGE_NAME="${IMAGE_NAME:-maas-e2e-gateway}"
POLICY="${POLICY_FILE:-$DEMO_DIR/config/ppe.yaml}"
HOST="${HOST_CONFIG_FILE:-$DEMO_DIR/config/praxis.yaml}"
[ -f "$POLICY" ] && [ -f "$HOST" ] || { echo "missing policy ($POLICY) or host config ($HOST)" >&2; exit 2; }
if [ "${SKIP_BUILD:-0}" != 1 ]; then
  IMAGE_NAME="$IMAGE_NAME" "$HERE/build-gateway.sh"
fi
TAG="$(cat "$BUILD/.last-tag-$IMAGE_NAME" 2>/dev/null)" || { echo "no built image for $IMAGE_NAME; run without SKIP_BUILD" >&2; exit 2; }
"$HERE/lib/preload-image.sh" "localhost/$IMAGE_NAME:$TAG"

# cluster resources first (they may define namespaces, SAs, CRs, ...)
MDIR="${MANIFESTS_DIR:-$DEMO_DIR/config/manifests}"
if [ "${APPLY_MANIFESTS:-auto}" != 0 ] && [ -d "$MDIR" ]; then
  while IFS= read -r f; do
    # SKIP_KEYCLOAK (passed through from up.sh) must hold here too: the sweep
    # must not re-apply the optional resources up.sh skipped.
    if [ "$(basename "$f")" = keycloak.yaml ] && [ "${SKIP_KEYCLOAK:-0}" = 1 ]; then continue; fi
    # subscriptions.yaml is up.sh's create-if-absent business: re-applying the
    # fixtures here would undo an operator's live state on an existing CR (a
    # rerun must leave a withdrawn subscription alone; up.sh creates only what
    # is missing, and RESET_SUBSCRIPTIONS=1 is the only thing that resets).
    if [ "$(basename "$f")" = subscriptions.yaml ]; then continue; fi
    # Placeholder-bearing templates (CHECKSUM / IMAGE_NAME:TAG) are rendered
    # and applied by their owning steps — up.sh for the mocks and keyed
    # proxy, the deploy section below for the gateway. Applying the raw
    # placeholders here would flip their pod-template checksums and trigger
    # a wasteful extra rollout each.
    if grep -q 'CHECKSUM\|IMAGE_NAME:TAG' "$f"; then continue; fi
    if grep -q '^kind:' "$f"; then echo "[manifests] apply $f"; $K apply -f "$f" >/dev/null; fi
  done < <(find "$MDIR" -type f \( -name '*.yaml' -o -name '*.yml' -o -name '*.json' \) | sort)
fi

$K get ns ppe >/dev/null 2>&1 || $K create ns ppe >/dev/null
# Provider Secret: both fake keys, NO trailing newline; created if absent, missing keys
# staged on an older Secret, existing (e.g. rotated) values never touched.
. "$HERE/lib/provider-secret.sh"; ensure_provider_secret
ARGS=(--from-file="policy.yaml=$POLICY")
[ "$(basename "$POLICY")" = policy.yaml ] || ARGS+=(--from-file="$(basename "$POLICY")=$POLICY")
for f in ${EXTRA_POLICY_FILES:-}; do ARGS+=(--from-file="$(basename "$f")=$f"); done
$K -n ppe create configmap ppegw-policy "${ARGS[@]}" --dry-run=client -o yaml | $K apply -f - >/dev/null
$K -n ppe create configmap ppegw-host-config --from-file=config.yaml="$HOST" --dry-run=client -o yaml | $K apply -f - >/dev/null
SUM="$(cat "$POLICY" "$HOST" ${EXTRA_POLICY_FILES:-} | shasum | cut -c1-16)"
sed -e "s#localhost/IMAGE_NAME:TAG#localhost/$IMAGE_NAME:$TAG#" -e "s#CHECKSUM#$SUM#" "$DEMO_DIR/config/manifests/gateway.yaml" | $K apply -f - >/dev/null
if ! $K -n ppe rollout status deploy/ppegw --timeout=180s; then
  echo "--- rollout failed; gateway log tail ---" >&2
  $K -n ppe logs deploy/ppegw --tail=40 2>&1 >&2 || true
  exit 1
fi
# A completed rollout does not prove the gateway answers; probe it and fail
# when the retries exhaust (no request succeeded).
GW_UP=0
for i in $(seq 1 30); do
  if $K -n toolbox exec deploy/toolbox -- curl -s -o /dev/null -m 2 http://ppegw.ppe.svc.cluster.local:8080/ 2>/dev/null; then GW_UP=1; break; fi
  sleep 1
done
[ "$GW_UP" = 1 ] || { echo "gateway connectivity check failed: the toolbox pod could not reach ppegw:8080 in 30 tries" >&2; exit 1; }
echo "gateway ready: localhost/$IMAGE_NAME:$TAG  policy=$POLICY  host=$HOST"
