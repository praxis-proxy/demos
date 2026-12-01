#!/usr/bin/env bash
# A hub in front of two llm-d sites, behind a litellm front door, mTLS on every hop.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
LLMD_CHART="$HERE/../grid-llmd-litellm/charts/llmd-site"
# The grid commit that added the consumer's client-certificate mode; any later ref works.
GRID_PIN=34945509
GRID_REF=${GRID_REF:-$GRID_PIN}
if [[ -z ${GRID_REPO:-} ]]; then
  GRID_REPO="${XDG_CACHE_HOME:-$HOME/.cache}/grid-llmd-litellm-mtls/grid"
  [[ -d $GRID_REPO/.git ]] || git clone -q https://github.com/praxis-proxy/grid.git "$GRID_REPO"
  git -C "$GRID_REPO" fetch -q origin "$GRID_REF" 2>/dev/null || git -C "$GRID_REPO" fetch -q origin
  git -C "$GRID_REPO" checkout -q --detach "$GRID_REF" 2>/dev/null || git -C "$GRID_REPO" checkout -q --detach FETCH_HEAD
fi
git -C "$GRID_REPO" merge-base --is-ancestor "$GRID_PIN" HEAD 2>/dev/null \
  || { echo "$GRID_REPO lacks grid $GRID_PIN, the consumer client-certificate mode; use grid v0.3.3 or later" >&2; exit 1; }
CHARTS="$GRID_REPO/charts"
NET=${NET:-grid-mtls-net}
SUBNET=${SUBNET:-10.91.0.0/24}
HUB=hub
SERVING="site-a site-b"
CLUSTERS="$HUB $SERVING"
METALLB=${METALLB:-https://raw.githubusercontent.com/metallb/metallb/v0.14.9/config/manifests/metallb-native.yaml}
CERT_MANAGER=${CERT_MANAGER:-https://github.com/cert-manager/cert-manager/releases/download/v1.16.2/cert-manager.yaml}

# One pool per cluster, or two clusters claim the same address.
declare -A LB_RANGES=(
  [hub]="10.91.0.180-10.91.0.199"
  [site-a]="10.91.0.200-10.91.0.219"
  [site-b]="10.91.0.220-10.91.0.239"
)

ctx() { echo "kind-grid-mtls-$1"; }
k()   { kubectl --context "$(ctx "$1")" "${@:2}"; }
h()   { helm --kube-context "$(ctx "$1")" "${@:2}"; }
secret_key() { # <cluster> <ns> <secret> <key>; go-template because keys like ca.crt hold a dot
  k "$1" -n "$2" get secret "$3" -o go-template="{{index .data \"$4\"}}" | base64 -d
}
copy_tls() { # <from> <ns> <secret> <to> <ns> <target>
  secret_key "$1" "$2" "$3" tls.crt > "$WORK/tls.crt"
  secret_key "$1" "$2" "$3" tls.key > "$WORK/tls.key"
  k "$4" -n "$5" create secret tls "$6" --cert="$WORK/tls.crt" --key="$WORK/tls.key" \
    --dry-run=client -o yaml | k "$4" apply -f - >/dev/null
  rm -f "$WORK/tls.key"
}
copy_ca() { # <from> <ns> <secret> <to> <ns> <target>
  secret_key "$1" "$2" "$3" ca.crt \
    | k "$4" -n "$5" create secret generic "$6" --from-file=ca.crt=/dev/stdin \
      --dry-run=client -o yaml | k "$4" apply -f - >/dev/null
}
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

echo "== podman network $NET =="
podman network exists "$NET" 2>/dev/null || podman network create --subnet "$SUBNET" "$NET"

echo "== kind clusters =="
for c in $CLUSTERS; do
  kind get clusters 2>/dev/null | grep -qx "grid-mtls-$c" \
    || KIND_EXPERIMENTAL_PODMAN_NETWORK="$NET" kind create cluster --name "grid-mtls-$c"
done

echo "== MetalLB =="
for c in $CLUSTERS; do
  k "$c" apply -f "$METALLB" >/dev/null
  k "$c" -n metallb-system wait --for=condition=available deployment/controller --timeout=180s >/dev/null
  k "$c" -n metallb-system wait --for=condition=ready pod -l component=speaker --timeout=180s >/dev/null
  for _ in $(seq 1 30); do
    if k "$c" apply -f - <<EOF >/dev/null 2>&1
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata: { name: grid-mtls, namespace: metallb-system }
spec: { addresses: [ ${LB_RANGES[$c]} ] }
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata: { name: grid-mtls, namespace: metallb-system }
spec: { ipAddressPools: [ grid-mtls ] }
EOF
    then break; fi
    sleep 5
  done
  k "$c" -n metallb-system get ipaddresspool grid-mtls >/dev/null
  k "$c" create namespace grid --dry-run=client -o yaml | k "$c" apply -f - >/dev/null
done

echo "== cert-manager on the hub =="
k "$HUB" apply -f "$CERT_MANAGER" >/dev/null
for d in cert-manager cert-manager-webhook cert-manager-cainjector; do
  k "$HUB" -n cert-manager rollout status "deployment/$d" --timeout=300s >/dev/null
done

echo "== llm-d on the serving sites =="
for s in $SERVING; do
  h "$s" upgrade --install llmd-site "$LLMD_CHART" -n grid --set site="$s" --wait --timeout 300s >/dev/null
done

echo "== Grid identities, issued on the hub =="
# The webhook admits Certificates shortly after it reports ready.
for _ in $(seq 1 30); do
  if h "$HUB" upgrade --install grid-enrollment "$CHARTS/grid-enrollment" \
      -n grid-enrollment --create-namespace --values "$HERE/values/hub-grid-enrollment.yaml" >/dev/null 2>&1
  then break; fi
  sleep 5
done
for c in $CLUSTERS; do
  for _ in $(seq 1 60); do
    k "$HUB" -n grid-enrollment get secret "grid-${c}" >/dev/null 2>&1 && break
    sleep 5
  done
  k "$HUB" -n grid-enrollment get secret "grid-${c}" >/dev/null
done

echo "== the front door CA, on the hub =="
k "$HUB" apply -f "$HERE/frontdoor-ca.yaml" >/dev/null
for cert in cert-manager/frontdoor-root-ca litellm/litellm-client grid/consumer-listener; do
  k "$HUB" -n "${cert%%/*}" wait --for=condition=Ready "certificate/${cert##*/}" --timeout=180s >/dev/null
done

echo "== an operator and the topology per cluster =="
# The identity and the Grid CA; in a fleet an ACM or OCM policy delivers these.
for c in $CLUSTERS; do
  copy_tls "$HUB" grid-enrollment "grid-${c}" "$c" grid grid-site-identity
  copy_ca "$HUB" grid-enrollment "grid-${c}" "$c" grid grid-ca
  # No --wait: the operator waits for the GridNetwork that grid-site declares.
  h "$c" upgrade --install grid-operator "$CHARTS/grid-operator" -n grid \
    --values "$HERE/values/${c}-grid-operator.yaml" >/dev/null
  h "$c" upgrade --install grid-site "$CHARTS/grid-site" -n grid \
    --values "$HERE/values/${c}-grid-site.yaml" --wait --timeout 300s >/dev/null
  k "$c" -n grid rollout status deployment/grid-operator --timeout=300s >/dev/null
done

echo "== provider gateways on the serving sites =="
for s in $SERVING; do
  h "$s" upgrade --install provider-gateway "$CHARTS/praxis-gateway" -n grid \
    --values "$HERE/values/${s}-provider-gateway.yaml" --wait --timeout 300s >/dev/null
done

echo "== the consumer gateway on the hub =="
h "$HUB" upgrade --install consumer-gateway "$CHARTS/praxis-gateway" -n grid \
  --values "$HERE/values/hub-consumer-gateway.yaml" --wait --timeout 300s >/dev/null

echo
echo "Topology up. Front door: $HERE/litellm/start-litellm.sh"
