#!/usr/bin/env bash
# Deploy litellm on the hub and mint a caller key; cert-manager already issued its certificate.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
HUB_CTX=${HUB_CTX:-kind-grid-mtls-hub}
MODEL=${MODEL:-Qwen/Qwen3-0.6B}
MASTER_KEY=${MASTER_KEY:-sk-master-grid-mtls}
SALT_KEY=${SALT_KEY:-salt-grid-mtls}
PORT=${PORT:-4000}
k() { kubectl --context "$HUB_CTX" -n litellm "$@"; }

k create secret generic litellm-keys \
  --from-literal=master="$MASTER_KEY" --from-literal=salt="$SALT_KEY" \
  --dry-run=client -o yaml | k apply -f - >/dev/null
k apply -f "$HERE/litellm.yaml" >/dev/null
k rollout status deployment/litellm-db --timeout=300s >/dev/null
echo "waiting for litellm"
k rollout status deployment/litellm --timeout=600s >/dev/null

# Mint a caller key over a short-lived port-forward; the master key only administers.
k port-forward service/litellm "${PORT}:4000" >/dev/null 2>&1 &
FORWARD=$!
trap 'kill "$FORWARD" 2>/dev/null' EXIT
for _ in $(seq 1 30); do
  curl -sf "http://127.0.0.1:${PORT}/health/readiness" >/dev/null 2>&1 && break
  sleep 1
done
CALLER_KEY=$(curl -sf "http://127.0.0.1:${PORT}/key/generate" \
  -H "Authorization: Bearer ${MASTER_KEY}" \
  -H 'Content-Type: application/json' \
  -d "{\"models\":[\"${MODEL}\"],\"key_alias\":\"grid-demo-caller-$RANDOM\"}" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["key"])')

echo "front door:  kubectl --context $HUB_CTX -n litellm port-forward service/litellm ${PORT}:4000"
echo "caller key:  ${CALLER_KEY}"
