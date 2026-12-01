#!/usr/bin/env bash
# Front door for the two-site Grid topology, reaching the consumer gateways over mTLS.
#
# litellm is the auth boundary for callers: it holds a key store, the master key
# administers it, and callers present a virtual key minted per caller. Toward the
# grid it presents its own certificate, spiffe://frontdoor.internal/litellm,
# from the front door CA on the hub. That CA is not the Grid CA, which only
# identifies sites to each other. The consumer gateways admit this identity and
# nothing else, so no key crosses into the grid and no caller skips the front door.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
CTX_A=${CTX_A:-kind-grid-mtls-site-a}
CTX_B=${CTX_B:-kind-grid-mtls-site-b}
HUB_CTX=${HUB_CTX:-$CTX_A}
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

lb_ip() {
  kubectl --context "$1" -n grid get svc consumer-gateway \
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}'
}

IP_A=$(lb_ip "$CTX_A")
IP_B=$(lb_ip "$CTX_B")
[[ -n $IP_A && -n $IP_B ]] || { echo "a consumer gateway has no load balancer address" >&2; exit 1; }

# The front door's identity and its CA, read from the Secret cert-manager wrote
# on the hub. httpx takes the certificate and key as one PEM file.
secret_key() {
  kubectl --context "$HUB_CTX" -n frontdoor-ca get secret frontdoor-litellm \
    -o go-template="{{index .data \"$1\"}}" | base64 -d
}
mkdir -p "$CERTS"
chmod 700 "$CERTS"
{ secret_key tls.crt; secret_key tls.key; } > "$CERTS/client.pem"
secret_key ca.crt > "$CERTS/ca.crt"
chmod 600 "$CERTS/client.pem"

# Both sites carry the same model name. litellm picks an entry; Grid picks the
# site that serves it, so this is a front door, not a load balancer.
#
# hosted_vllm, not openai: litellm's openai provider builds its own HTTP client
# and does not present SSL_CERTIFICATE, while hosted_vllm goes through litellm's
# shared client, which does. Each entry dials the consumer by the name its server
# certificate carries, site-<x>.frontdoor.internal, mapped to its address below.
cat > "$CONFIG" <<YAML
model_list:
  - model_name: ${MODEL}
    litellm_params:
      model: hosted_vllm/${MODEL}
      api_base: https://site-a.frontdoor.internal:8080/v1
      api_key: unused
    model_info:
      id: site-a-entry
  - model_name: ${MODEL}
    litellm_params:
      model: hosted_vllm/${MODEL}
      api_base: https://site-b.frontdoor.internal:8080/v1
      api_key: unused
    model_info:
      id: site-b-entry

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

# SSL_CERTIFICATE is the client identity, SSL_VERIFY the front door CA the
# gateways' listener certificates are checked against. httpx carries the client certificate and
# litellm's default aiohttp transport does not, hence DISABLE_AIOHTTP_TRANSPORT.
podman run -d --name "$NAME" --network "$NET" -p "${PORT}:4000" \
  --add-host "site-a.frontdoor.internal:${IP_A}" \
  --add-host "site-b.frontdoor.internal:${IP_B}" \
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

# Mint a caller key. The master key administers; it is not what a caller uses.
CALLER_KEY=$(curl -sf "http://127.0.0.1:${PORT}/key/generate" \
  -H "Authorization: Bearer ${MASTER_KEY}" \
  -H 'Content-Type: application/json' \
  -d "{\"models\":[\"${MODEL}\"],\"key_alias\":\"grid-demo-caller-$RANDOM\"}" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["key"])')

echo "site A entry: https://site-a.frontdoor.internal:8080 (${IP_A})"
echo "site B entry: https://site-b.frontdoor.internal:8080 (${IP_B})"
echo "front door:   http://127.0.0.1:${PORT}"
echo "caller key:   ${CALLER_KEY}"
