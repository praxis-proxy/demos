#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Idempotent bring-up of the demo environment (Kind + Podman): the cluster,
# the mock services, the providers, the gateway.
#   tools/up.sh                    everything; first run ~25-40 min (the Rust build ≈ 9 min,
#                                  ollama model pulls run in the background)
#   SKIP_BUILD=1 tools/up.sh       reuse the last built gateway image
#   SKIP_PROVIDERS=1 tools/up.sh   no ollama pods (light: gateway + mocks + httpbin only)
#   SKIP_KEYCLOAK=1 tools/up.sh    no Keycloak (the OIDC scenario needs it)
#   SKIP_GATEWAY=1 tools/up.sh     no gateway build/deploy (cluster + mocks only)
#   POLICY_FILE=... HOST_CONFIG_FILE=... tools/up.sh   deploy a specific config pair
#   RESET_SUBSCRIPTIONS=1 tools/up.sh   re-apply the subscription fixtures and patch
#                                       them Active (the clean demo state)
# Re-running is safe: every step is `kubectl apply` / skip-if-present, and
# existing Subscription CRs are left untouched — an operator's live withdrawal
# (phase Inactive) survives a rerun; RESET_SUBSCRIPTIONS=1 undoes it on purpose.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/lib/env.sh"
command -v podman >/dev/null && podman machine list --format '{{.Running}}' 2>/dev/null | grep -q true || { echo "podman machine is not running" >&2; exit 1; }
for t in kind kubectl cargo jq envsubst perl git yq; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }; done

if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then echo "[up] kind cluster $CLUSTER exists"
else echo "[up] creating kind cluster $CLUSTER"; kind create cluster --name "$CLUSTER" --wait 180s; fi
"$HERE/lib/coredns-host-search.sh"

echo "[up] preloading host-cached images into the node"
"$HERE/lib/preload-image.sh" docker.io/ollama/ollama:latest quay.io/keycloak/keycloak:26.6 docker.io/kennethreitz/httpbin:latest \
  docker.io/library/python:3.12-alpine docker.io/curlimages/curl:8.10.1 2>/dev/null || true

echo "[up] toolbox, namespaces, MaaS Subscription CRD + CRs, demo ServiceAccounts"
$K apply -f "$DEMO_DIR/config/manifests/toolbox.yaml" >/dev/null
for ns in maas providers ppe maas-demo; do $K get ns "$ns" >/dev/null 2>&1 || $K create ns "$ns" >/dev/null; done
$K apply -f "$DEMO_DIR/config/manifests/serviceaccounts-rbac.yaml" >/dev/null
$K apply -f "$DEMO_DIR/config/manifests/subscription-crd.yaml" >/dev/null
$K wait --for=condition=Established crd/subscriptions.maas.opendatahub.io --timeout=60s >/dev/null
# Subscription fixtures are CREATE-IF-ABSENT: a rerun must never undo an
# operator's live state. A withdrawal is an existing CR whose phase was
# patched Inactive, so neither the fixture apply nor the Active patch may
# touch an existing CR — a failed read of the existing set aborts setup
# rather than letting the fixtures back over it. RESET_SUBSCRIPTIONS=1
# re-applies every fixture and patches Active: the explicit opt-in for
# operators who want the clean demo state.
existing=" $($K -n maas get subscriptions.maas.opendatahub.io -o jsonpath='{.items[*].metadata.name}') "
if [ "${RESET_SUBSCRIPTIONS:-0}" = 1 ]; then echo "[up] RESET_SUBSCRIPTIONS=1: re-applying the subscription fixtures and patching Active"; fi
for s in $(jq -r '.items[].metadata.name' "$DEMO_DIR/services/subscriptions.json"); do
  if [ "${RESET_SUBSCRIPTIONS:-0}" != 1 ] && [[ "$existing" == *" $s "* ]]; then
    echo "[up] subscription $s exists; its live state (phase included) is left untouched — RESET_SUBSCRIPTIONS=1 to reset"
    continue
  fi
  yq e "select(.metadata.name == \"$s\")" "$DEMO_DIR/config/manifests/subscriptions.yaml" | $K apply -f - >/dev/null
  $K -n maas patch subscriptions.maas.opendatahub.io "$s" --subresource=status --type=merge -p '{"status":{"phase":"Active"}}' >/dev/null
done

echo "[up] httpbin, mock-maas, mock-model, keyed-ollama"
$K apply -f "$DEMO_DIR/config/manifests/httpbin.yaml" >/dev/null
$K -n maas create configmap mock-maas-src --from-file=maas_api.py="$DEMO_DIR/services/maas_api.py" --dry-run=client -o yaml | $K apply -f - >/dev/null
$K -n maas create configmap mock-maas-data --from-file=api-keys.json="$DEMO_DIR/services/api-keys.json" \
  --from-file=subscriptions-fallback.json="$DEMO_DIR/services/subscriptions.json" --dry-run=client -o yaml | $K apply -f - >/dev/null
sed "s#CHECKSUM#$(shasum "$DEMO_DIR/services/maas_api.py" | cut -c1-12)#" "$DEMO_DIR/config/manifests/mock-maas.yaml" | $K apply -f - >/dev/null
$K -n providers create configmap mock-model-src --from-file=mock_model.py="$DEMO_DIR/services/mock_model.py" --dry-run=client -o yaml | $K apply -f - >/dev/null
sed "s#CHECKSUM#$(shasum "$DEMO_DIR/services/mock_model.py" | cut -c1-12)#" "$DEMO_DIR/config/manifests/mock-model.yaml" | $K apply -f - >/dev/null
$K -n providers create configmap keyed-ollama-src --from-file=keyed_ollama.py="$DEMO_DIR/services/keyed_ollama.py" --dry-run=client -o yaml | $K apply -f - >/dev/null
sed "s#CHECKSUM#$(shasum "$DEMO_DIR/services/keyed_ollama.py" | cut -c1-12)#" "$DEMO_DIR/config/manifests/keyed-ollama.yaml" | $K apply -f - >/dev/null

if [ "${SKIP_KEYCLOAK:-0}" != 1 ]; then echo "[up] keycloak"; $K apply -f "$DEMO_DIR/config/manifests/keycloak.yaml" >/dev/null; fi
if [ "${SKIP_PROVIDERS:-0}" != 1 ]; then
  echo "[up] ollama providers (model pulls run in the background; pods turn Ready when pulled)"
  # The isolation applies BEFORE the workloads it governs: a NetworkPolicy
  # with label selectors is valid with no matching pods, so installing it
  # first means the providers never run unisolated — not even in the
  # window between their creation and a later policy apply.
  # Enforced by kindnetd in the current kindest/node image (verified live —
  # see the file header for the discriminator); the same shape applies on
  # any policy-capable CNI an adopter runs.
  $K apply -f "$DEMO_DIR/config/manifests/network-policies.yaml" >/dev/null
  NAME=a PMODEL="qwen2.5:0.5b" ALIAS="qwen2.5"  envsubst '${NAME} ${PMODEL} ${ALIAS}' < "$DEMO_DIR/config/manifests/provider.yaml.tmpl" | $K apply -f - >/dev/null
  NAME=b PMODEL="llama3.2:1b"  ALIAS="llama3.2" envsubst '${NAME} ${PMODEL} ${ALIAS}' < "$DEMO_DIR/config/manifests/provider.yaml.tmpl" | $K apply -f - >/dev/null
fi

for d in "toolbox deploy/toolbox" "providers deploy/httpbin" "providers deploy/mock-model" "providers deploy/keyed-ollama" "maas deploy/mock-maas"; do
  set -- $d; $K -n "$1" rollout status "$2" --timeout=240s
done
[ "${SKIP_KEYCLOAK:-0}" = 1 ] || $K -n keycloak rollout status deploy/keycloak --timeout=300s

if [ "${SKIP_GATEWAY:-0}" != 1 ]; then echo "[up] gateway"; SKIP_KEYCLOAK="${SKIP_KEYCLOAK:-0}" "$HERE/redeploy.sh"; fi

if [ "${SKIP_PROVIDERS:-0}" != 1 ]; then
  echo "[up] waiting for the ollama pods (model pull; up to 20 min on a first run)"
  $K -n providers rollout status deploy/ollama-a --timeout=1200s || echo "[up] WARNING: ollama-a not ready (still pulling?)"
  $K -n providers rollout status deploy/ollama-b --timeout=1200s || echo "[up] WARNING: ollama-b not ready (still pulling?)"
fi
echo "[up] smoke"
"$HERE/smoke.sh" || echo "[up] smoke reported failures (see above)"
echo "[up] done. Mac access: tools/portforward.sh start"
