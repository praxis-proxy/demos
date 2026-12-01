#!/usr/bin/env bash
# litellm front door: callers present a virtual key, litellm presents its front door certificate.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
HUB_CTX=${HUB_CTX:-kind-grid-mtls-hub}
NET=${NET:-grid-mtls-net}
MODEL=${MODEL:-Qwen/Qwen3-0.6B}
MASTER_KEY=${MASTER_KEY:-sk-master-grid-mtls}
SALT_KEY=${SALT_KEY:-salt-grid-mtls}
PORT=${PORT:-4000}
NAME=${NAME:-litellm-mtls-frontdoor}
DB=${DB:-litellm-mtls-db}
IMAGE=${IMAGE:-ghcr.io/berriai/litellm:main-stable}
CONFIG="$HERE/config.yaml"
CERTS="$HERE/certs"

HUB_IP=$(kubectl --context "$HUB_CTX" -n grid get svc consumer-gateway \
  -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
[[ -n $HUB_IP ]] || { echo "the hub consumer gateway has no load balancer address" >&2; exit 1; }

# httpx wants the certificate and key in one PEM.
secret_key() {
  kubectl --context "$HUB_CTX" -n frontdoor-ca get secret frontdoor-litellm \
    -o go-template="{{index .data \"$1\"}}" | base64 -d
}
mkdir -p "$CERTS"
chmod 700 "$CERTS"
{ secret_key tls.crt; secret_key tls.key; } > "$CERTS/client.pem"
secret_key ca.crt > "$CERTS/ca.crt"
chmod 600 "$CERTS/client.pem"

# hosted_vllm, not openai: only litellm's shared client presents SSL_CERTIFICATE.
cat > "$CONFIG" <<YAML
model_list:
  - model_name: ${MODEL}
    litellm_params:
      model: hosted_vllm/${MODEL}
      api_base: https://hub.frontdoor.internal:8080/v1
      api_key: unused

general_settings:
  master_key: ${MASTER_KEY}

litellm_settings:
  drop_params: true
YAML

podman rm -f "$NAME" "$DB" >/dev/null 2>&1 || true

podman run -d --name "$DB" --network "$NET" \
  -e POSTGRES_USER=litellm -e POSTGRES_PASSWORD=litellm -e POSTGRES_DB=litellm \
  docker.io/library/postgres:16-alpine >/dev/null
for _ in $(seq 1 30); do
  podman exec "$DB" pg_isready -U litellm >/dev/null 2>&1 && break
  sleep 2
done

# httpx presents SSL_CERTIFICATE; litellm's default aiohttp transport does not.
# The image runs as 65532; map this user to it so the 0600 key stays readable.
podman run -d --name "$NAME" --network "$NET" -p "${PORT}:4000" \
  --userns=keep-id:uid=65532,gid=65532 \
  --add-host "hub.frontdoor.internal:${HUB_IP}" \
  -e LITELLM_MASTER_KEY="$MASTER_KEY" \
  -e LITELLM_SALT_KEY="$SALT_KEY" \
  -e DATABASE_URL="postgresql://litellm:litellm@${DB}:5432/litellm" \
  -e SSL_CERTIFICATE=/certs/client.pem \
  -e SSL_VERIFY=/certs/ca.crt \
  -e DISABLE_AIOHTTP_TRANSPORT=True \
  -v "$CONFIG":/app/config.yaml:ro,Z \
  -v "$CERTS":/certs:ro,Z \
  "$IMAGE" \
  --config /app/config.yaml --port 4000 >/dev/null

echo "waiting for the front door"
for _ in $(seq 1 60); do
  curl -sf "http://127.0.0.1:${PORT}/health/readiness" >/dev/null 2>&1 && break
  sleep 5
done

# Mint a caller key; the master key only administers.
CALLER_KEY=$(curl -sf "http://127.0.0.1:${PORT}/key/generate" \
  -H "Authorization: Bearer ${MASTER_KEY}" \
  -H 'Content-Type: application/json' \
  -d "{\"models\":[\"${MODEL}\"],\"key_alias\":\"grid-demo-caller-$RANDOM\"}" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["key"])')

echo "hub entry:    https://hub.frontdoor.internal:8080 (${HUB_IP})"
echo "front door:   http://127.0.0.1:${PORT}"
echo "caller key:   ${CALLER_KEY}"
