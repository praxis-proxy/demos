# grid-llmd-litellm-mtls

[grid-llmd-litellm](../grid-llmd-litellm/) with mTLS on the last plaintext hop:
litellm to the consumer gateway.

In the plain demo the consumer gateway runs `auth.mode: none` behind litellm, and
anything that reaches its address routes inference. Here the consumer listener
requires a client certificate from the Grid CA, and admits one identity:
`spiffe://grid.internal/frontdoor/litellm`. A request without it fails the TLS
handshake and never reaches a filter. Every hop in the request path is now mTLS
with a SPIFFE ID check:

| Hop | Client presents | Server admits |
|---|---|---|
| litellm → consumer gateway | `spiffe://grid.internal/frontdoor/litellm` | that ID only |
| consumer → peer provider gateway | `spiffe://grid.internal/site/<site>` | the listed sites |
| signals pull | `spiffe://grid.internal/site/<site>` | the listed sites |

Callers still authenticate to litellm with a virtual key. litellm is the only
holder of a front-door certificate, so it stays the only way into the grid.

Everything else is the plain demo: two kind clusters, Local membership with no
SWIM, identities issued on the hub by cert-manager with no enrollment service, and
the same llm-d layer, which this demo installs from
`../grid-llmd-litellm/charts/llmd-site`. Read that README for the grid itself;
this one covers what differs.

## Prerequisites

kubectl, helm, kind, podman, and a grid checkout whose `praxis-gateway` chart has
`auth.mode: client-certificate`. The images are Grid v0.3.2.

The clusters, network and addresses are separate from the plain demo
(`grid-mtls-site-a`, `grid-mtls-site-b`, `grid-mtls-net`, `10.91.0.0/24`), so
both can run at once.

## Install

```bash
GRID_REPO=~/grid ./up.sh
CTX_A=kind-grid-mtls-site-a CTX_B=kind-grid-mtls-site-b NET=grid-mtls-net \
  ./litellm/start-litellm.sh
```

`up.sh` runs the plain demo's steps with one addition: after the site identities,
it applies [`frontdoor-certificate.yaml`](frontdoor-certificate.yaml) on the hub.
That Certificate is issued by the same `grid-ca` Issuer that signs the sites, and
carries only a SPIFFE URI and `client auth`:

```yaml
spec:
  secretName: frontdoor-litellm
  uris:
    - spiffe://grid.internal/frontdoor/litellm
  usages: [digital signature, client auth]
  issuerRef:
    name: grid-ca
```

It has no DNS name and no server usage, so it cannot serve, and its ID is not a
site, so no provider gateway admits it.

## The consumer gateway

The consumer values differ from the plain demo in two places:

```yaml
praxisConfig:
  render:
    auth:
      mode: client-certificate
      clientCertificate:
        spiffeIds:
          - spiffe://grid.internal/frontdoor/litellm

listenerTls:
  secretName: grid-site-identity
```

The chart renders that as a TLS listener that verifies callers against the Grid
CA in `gridIdentity` and requires a listed SPIFFE ID:

```yaml
listeners:
  - name: gateway
    address: "0.0.0.0:8080"
    tls:
      certificates:
        - cert_path: "/etc/praxis/listener-tls/tls.crt"
          key_path: "/etc/praxis/listener-tls/tls.key"
      client_ca:
        ca_path: "/etc/praxis/tls/ca.crt"
      client_cert_mode: require_named
      trusted_spiffe_ids:
        - "spiffe://grid.internal/frontdoor/litellm"
```

The list is required. The Grid CA also signs every site, so without it any site
certificate would pass as a caller. With the mode set, the chart no longer asks
for `allowUnauthenticatedExposure` on the LoadBalancer Service, since the
listener authenticates every connection itself.

The server certificate is the site identity, which names
`site-<x>.grid.internal`. litellm dials that name and checks it against the Grid
CA.

## The front door

`start-litellm.sh` reads the front door's certificate and the Grid CA from the
hub Secret `frontdoor-litellm` into `litellm/certs/`, which git ignores, and
mounts them into the container. Three settings make litellm present it:

| Setting | Why |
|---|---|
| `SSL_CERTIFICATE=/certs/client.pem` | the client certificate and key, one PEM |
| `SSL_VERIFY=/certs/ca.crt` | the CA the gateways' certificates are checked against |
| `DISABLE_AIOHTTP_TRANSPORT=True` | the default aiohttp transport does not carry a client certificate; httpx does |

The model entries use `hosted_vllm/`, not `openai/`. litellm's openai provider
builds its own HTTP client and does not present `SSL_CERTIFICATE`, while
`hosted_vllm` goes through litellm's shared client, which does. Each entry dials
`https://site-<x>.grid.internal:8080/v1`, and `--add-host` maps the name to the
consumer's load balancer address.

## Verify

The request and the response headers are the plain demo's:

```bash
curl -si http://127.0.0.1:4000/v1/chat/completions \
  -H "Authorization: Bearer $CALLER_KEY" \
  -H 'Content-Type: application/json' \
  -d '{"model":"Qwen/Qwen3-0.6B","messages":[{"role":"user","content":"hello"}]}'
```

What is new is that nothing else gets in. From a container on the demo network,
a client with no certificate fails the handshake:

```bash
podman run --rm --network grid-mtls-net \
  --add-host site-a.grid.internal:10.91.0.203 \
  -v "$PWD/litellm/certs:/certs:ro,Z" \
  docker.io/curlimages/curl:8.11.1 \
  -sS --cacert /certs/ca.crt https://site-a.grid.internal:8080/v1/models
```

The front door's certificate gets through:

```bash
podman run --rm --network grid-mtls-net \
  --add-host site-a.grid.internal:10.91.0.203 \
  -v "$PWD/litellm/certs:/certs:ro,Z" \
  docker.io/curlimages/curl:8.11.1 \
  -sS --cacert /certs/ca.crt --cert /certs/client.pem \
  https://site-a.grid.internal:8080/v1/models
```

A site certificate is from the same CA but is not on the list, so it is refused
too. Try site-b's identity against site-a's consumer:

```bash
kubectl --context kind-grid-mtls-site-b -n grid get secret grid-site-identity \
  -o go-template='{{index .data "tls.crt"}}' | base64 -d > /tmp/site-b.pem
kubectl --context kind-grid-mtls-site-b -n grid get secret grid-site-identity \
  -o go-template='{{index .data "tls.key"}}' | base64 -d >> /tmp/site-b.pem

podman run --rm --network grid-mtls-net \
  --add-host site-a.grid.internal:10.91.0.203 \
  -v "$PWD/litellm/certs:/certs:ro,Z" -v /tmp/site-b.pem:/site-b.pem:ro,Z \
  docker.io/curlimages/curl:8.11.1 \
  -sS --cacert /certs/ca.crt --cert /site-b.pem \
  https://site-a.grid.internal:8080/v1/models

rm /tmp/site-b.pem
```

## Renewal

The front door's certificate lasts 30 days and cert-manager renews it 10 days
before expiry. Renewal rewrites the hub Secret only. Run `start-litellm.sh` again
to copy the new one and restart the container; in a fleet, whatever delivers the
site identities delivers this one too.

## Addresses

| Site | Provider and signals | Consumer |
|---|---|---|
| site-a | 10.91.0.202 | 10.91.0.203 |
| site-b | 10.91.0.222 | 10.91.0.223 |

## Teardown

```bash
kind delete cluster --name grid-mtls-site-a
kind delete cluster --name grid-mtls-site-b
podman rm -f litellm-mtls-frontdoor litellm-mtls-db && podman network rm grid-mtls-net
rm -rf litellm/certs
```
