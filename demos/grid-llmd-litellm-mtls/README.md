# grid-llmd-litellm-mtls

[grid-llmd-litellm](../grid-llmd-litellm/) with mTLS on the last plaintext hop:
litellm to the consumer gateway.

In the plain demo the consumer gateway runs `auth.mode: none` behind litellm, and
anything that reaches its address routes inference. Here the consumer listener
requires a client certificate from a front door CA that signs nothing but the
litellm hop. A request without one fails the TLS handshake and never reaches a
filter.

![Two trust domains: the front door CA secures litellm to the consumer gateways, the Grid CA secures everything between sites](diagrams/trust.svg)

## How it works

Two CAs run on the hub, each for one kind of hop. Neither one's certificates are
valid where the other's are expected.

| CA | Issues | Secures |
|---|---|---|
| Front door CA | litellm's client certificate, each consumer gateway's listener certificate | litellm to a consumer gateway |
| Grid CA | one identity per site | consumer to provider, across sites and locally; the signals pull |

A request takes these steps:

1. The caller sends a virtual key to litellm, which checks it against its key
   store. This is the only place a caller credential is checked.
2. litellm picks an entry, site-a or site-b, and opens mTLS to that consumer
   gateway at `site-<x>.frontdoor.internal`. It presents its front door
   certificate and checks the gateway's listener certificate against the front
   door CA.
3. The consumer gateway's listener verifies the client certificate against the
   front door CA. Anything else ends at the handshake, a Grid site certificate
   included. The gateway strips the Authorization
   header.
4. `grid_site_route` picks the site that serves the request, from the signals
   the operator pulls from each peer over Grid mTLS.
5. The consumer dials that site's provider gateway with its grid identity. The
   provider admits only the sites in the provider file the operator writes from
   its GridSites, so no values file lists them, and forwards to the local llm-d,
   where the EPP picks the pod.

litellm holds no Grid certificate and trusts no Grid CA, and no site certificate
passes the consumer listener. The front door can only enter the grid, and a site
cannot pose as the front door.

Everything else is the plain demo: two kind clusters, Local membership with no
SWIM and no ACM, site identities issued on the hub by cert-manager with no
enrollment service, and the same llm-d layer, which this demo installs from
`../grid-llmd-litellm/charts/llmd-site`. Read that README for the grid itself;
this one covers what differs.

## Prerequisites

kubectl, helm, kind, podman, and a grid checkout whose `praxis-gateway` chart has
`auth.mode: client-certificate` (praxis-proxy/grid#661). The images are Grid
v0.3.2.

The clusters, network and addresses are separate from the plain demo
(`grid-mtls-site-a`, `grid-mtls-site-b`, `grid-mtls-net`, `10.91.0.0/24`), so
both can run at once.

## Install

```bash
GRID_REPO=~/grid ./up.sh
CTX_A=kind-grid-mtls-site-a CTX_B=kind-grid-mtls-site-b NET=grid-mtls-net \
  ./litellm/start-litellm.sh
```

`up.sh` runs the plain demo's steps with two additions.

**The front door CA.** [`frontdoor-ca.yaml`](frontdoor-ca.yaml) creates it on the
hub in its own namespace, `frontdoor-ca`, apart from the Grid CA key in
`grid-enrollment`. A self-signed Issuer roots it, and a CA Issuer signs three
leaves:

| Certificate | Names | Usage |
|---|---|---|
| `frontdoor-litellm` | `litellm` | client auth |
| `consumer-site-a` | `site-a.frontdoor.internal` | server auth |
| `consumer-site-b` | `site-b.frontdoor.internal` | server auth |

**Delivery to each site.** Beside `grid-site-identity` and `grid-ca`, each
site's `grid` namespace gets the consumer's listener certificate as
`consumer-listener` and the front door CA bundle as `frontdoor-ca`.

## The consumer gateway

The consumer values differ from the plain demo in two places:

```yaml
praxisConfig:
  render:
    auth:
      mode: client-certificate
      clientCertificate:
        caSecretName: frontdoor-ca

listenerTls:
  secretName: consumer-listener
```

The chart renders that as:

```yaml
listeners:
  - name: gateway
    address: "0.0.0.0:8080"
    tls:
      certificates:
        - cert_path: "/etc/praxis/listener-tls/tls.crt"
          key_path: "/etc/praxis/listener-tls/tls.key"
      client_ca:
        ca_path: "/etc/praxis/client-ca/ca.crt"
      client_cert_mode: require
```

The listener admits any certificate the front door CA signs, which is why that
CA signs only this hop. The chart refuses the Grid CA Secrets as `caSecretName`. With the mode set, it
no longer asks for `allowUnauthenticatedExposure` on the LoadBalancer Service,
because the listener authenticates every connection itself. The gateway still
mounts its grid identity for the hops after it.

## The front door

`start-litellm.sh` reads litellm's certificate and the front door CA from the
hub Secret `frontdoor-litellm` into `litellm/certs/`, which git ignores, and
mounts them into the container. Three settings make litellm present it:

| Setting | Why |
|---|---|
| `SSL_CERTIFICATE=/certs/client.pem` | the client certificate and key, one PEM |
| `SSL_VERIFY=/certs/ca.crt` | the front door CA, which signs the consumer listeners |
| `DISABLE_AIOHTTP_TRANSPORT=True` | the default aiohttp transport does not carry a client certificate; httpx does |

The model entries use `hosted_vllm/`, not `openai/`. litellm's openai provider
builds its own HTTP client and does not present `SSL_CERTIFICATE`, while
`hosted_vllm` goes through litellm's shared client, which does. Each entry dials
`https://site-<x>.frontdoor.internal:8080/v1`, and `--add-host` maps the name to
the consumer's load balancer address.

## Verify

The request and the response headers are the plain demo's:

```bash
curl -si http://127.0.0.1:4000/v1/chat/completions \
  -H "Authorization: Bearer $CALLER_KEY" \
  -H 'Content-Type: application/json' \
  -d '{"model":"Qwen/Qwen3-0.6B","messages":[{"role":"user","content":"hello"}]}'
```

The rest checks that nothing else gets in. Each runs curl in a container on the
demo network:

```bash
probe() {
  podman run --rm --network grid-mtls-net \
    --add-host site-a.frontdoor.internal:10.91.0.203 \
    --userns=keep-id:uid=100,gid=101 \
    -v "$PWD/litellm/certs:/certs:ro,Z" \
    docker.io/curlimages/curl:8.11.1 -sS -o /dev/null -w '%{http_code}\n' \
    --cacert /certs/ca.crt "$@" \
    https://site-a.frontdoor.internal:8080/v1/chat/completions \
    -H 'Content-Type: application/json' \
    -d '{"model":"Qwen/Qwen3-0.6B","messages":[{"role":"user","content":"hi"}]}'
}
```

With no certificate, the handshake fails with `certificate required`:

```bash
probe
```

With litellm's certificate, the request gets through with `200`:

```bash
probe --cert /certs/client.pem
```

With a site identity, which the Grid CA signed, the handshake fails with
`unknown ca`:

```bash
for k in tls.crt tls.key; do
  kubectl --context kind-grid-mtls-site-b -n grid get secret grid-site-identity \
    -o go-template="{{index .data \"$k\"}}" | base64 -d
done > litellm/certs/site-b.pem
chmod 600 litellm/certs/site-b.pem
probe --cert /certs/site-b.pem
rm litellm/certs/site-b.pem
```

## Renewal

The front door certificates last 30 days, and cert-manager renews them 10 days
before expiry. Renewal rewrites the hub Secrets only. Run `up.sh` again to copy
the listener certificates to the sites, and `start-litellm.sh` to copy litellm's
and restart it.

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
