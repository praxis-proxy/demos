# grid-llmd-litellm-mtls

A litellm front door in front of one hub, which routes to two llm-d sites, with
mTLS on every hop.

In [grid-llmd-litellm](../grid-llmd-litellm/) litellm calls two consumer
gateways in plaintext, and they run `auth.mode: none`. Here litellm calls one
consumer gateway on a hub, and that listener requires a client certificate from
a front door CA that signs nothing but this hop. A request without one fails the
TLS handshake and never reaches a filter.

![litellm calls the hub over front door mTLS; the hub calls each site's provider gateway over Grid mTLS](diagrams/trust.svg)

## How it works

Three kind clusters:

| Cluster | Runs |
|---|---|
| hub | cert-manager with both CAs, the operator, and the consumer gateway |
| site-a, site-b | the operator, a provider gateway, and llm-d with its own serving gateway |

Two CAs run on the hub, each for one kind of hop. Neither one's certificates are
valid where the other's are expected.

| CA | Issues | Secures |
|---|---|---|
| Front door CA | litellm's client certificate, the hub consumer's listener certificate | litellm to the hub |
| Grid CA | one identity each for the hub and the sites | the hub to a site, and the signals pull |

A request takes these steps:

1. The caller sends a virtual key to litellm, which checks it against its key
   store. This is the only place a caller credential is checked.
2. litellm opens mTLS to the hub's consumer gateway at `hub.frontdoor.internal`.
   It presents its front door certificate and checks the listener's certificate
   against the front door CA.
3. The consumer gateway's listener verifies the client certificate against the
   front door CA. Anything else ends at the handshake, a Grid certificate
   included. The gateway strips the Authorization header.
4. `grid_site_route` picks a site from the signals the hub's operator pulls from
   each site over Grid mTLS.
5. The consumer dials that site's provider gateway with the hub's Grid identity.
   The provider admits only the sites in the provider file its operator writes
   from its GridSites, here only the hub, and forwards to llm-d's serving
   gateway, where the EPP picks the pod.

Each site runs two gateways in a row: grid's provider gateway, which is the
site's mTLS boundary, then llm-d's own serving gateway. Folding them into one
gateway per site is the direction, but this demo does not show it.

Membership is Local, with no SWIM and no ACM. Each cluster's values list its
peers: the hub lists both sites, and each site lists only the hub. Identities
are issued on the hub by cert-manager with no enrollment service, and `up.sh`
copies each to its cluster.

## Prerequisites

kubectl, helm, kind, podman, and a grid checkout whose `praxis-gateway` chart has
`auth.mode: client-certificate`: grid `main` at 34945509 or later, until a
release after v0.3.2 carries it. The images are Grid v0.3.2.

The clusters, network and addresses (`grid-mtls-*`, `grid-mtls-net`,
`10.91.0.0/24`) are separate from the plain demo, so both can run at once.

## Install

The grid charts come from a checkout pinned to the commit that added the
client-certificate mode:

```bash
git clone https://github.com/praxis-proxy/grid.git ~/grid
git -C ~/grid checkout 34945509
GRID_REPO=~/grid ./up.sh
./litellm/start-litellm.sh
```

kind on rootless podman needs delegated cgroups. Without `Delegate=yes` set for
the user service, run `up.sh` inside a delegated scope:

```bash
GRID_REPO=~/grid systemd-run --user --scope -p Delegate=yes -- ./up.sh
```

**The front door CA.** [`frontdoor-ca.yaml`](frontdoor-ca.yaml) creates it on the
hub in its own namespace, `frontdoor-ca`, apart from the Grid CA key in
`grid-enrollment`. A self-signed Issuer roots it, and a CA Issuer signs two
leaves:

| Certificate | Names | Usage |
|---|---|---|
| `frontdoor-litellm` | `litellm` | client auth |
| `consumer-hub` | `hub.frontdoor.internal` | server auth |

**The serving sites.** A site runs no consumer, so its GridNetwork lists the
provider gateway under `consumerGateways`. That entry is where the operator
writes the provider file. Each site's signals Service has its own address with
`Local` traffic policy, so a peer keeps its source address and the operator's
default per-source handshake cap applies.

## The consumer gateway

The hub's consumer values differ from the plain demo's in two places:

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
CA signs only this hop. The chart refuses the Grid CA Secrets as `caSecretName`.
With the mode set, it no longer asks for `allowUnauthenticatedExposure` on the
LoadBalancer Service, because the listener authenticates every connection
itself. The gateway still mounts its Grid identity for the hop to the sites.

## The front door

`start-litellm.sh` reads litellm's certificate and the front door CA from the
hub Secret `frontdoor-litellm` into `litellm/certs/`, which git ignores, and
mounts them into the container. Three settings make litellm present it:

| Setting | Why |
|---|---|
| `SSL_CERTIFICATE=/certs/client.pem` | the client certificate and key, one PEM |
| `SSL_VERIFY=/certs/ca.crt` | the front door CA, which signs the consumer listener |
| `DISABLE_AIOHTTP_TRANSPORT=True` | the default aiohttp transport does not carry a client certificate; httpx does |

The model entry uses `hosted_vllm/`, not `openai/`. litellm's openai provider
builds its own HTTP client and does not present `SSL_CERTIFICATE`, while
`hosted_vllm` goes through litellm's shared client, which does. The entry dials
`https://hub.frontdoor.internal:8080/v1`, and `--add-host` maps the name to the
hub consumer's load balancer address.

## Verify

```bash
curl -si http://127.0.0.1:4000/v1/chat/completions \
  -H "Authorization: Bearer $CALLER_KEY" \
  -H 'Content-Type: application/json' \
  -d '{"model":"Qwen/Qwen3-0.6B","messages":[{"role":"user","content":"hello"}]}'
```

litellm returns the upstream headers prefixed `llm_provider-`.
`llm_provider-x-grid-site` names the site that served the request, and
`llm_provider-via` shows two `1.1 praxis` hops: the hub consumer and the site's
provider gateway.

The rest checks that nothing else gets in. Each runs curl in a container on the
demo network:

```bash
probe() {
  podman run --rm --network grid-mtls-net \
    --add-host hub.frontdoor.internal:10.91.0.183 \
    --userns=keep-id:uid=100,gid=101 \
    -v "$PWD/litellm/certs:/certs:ro,Z" \
    docker.io/curlimages/curl:8.11.1 -sS -o /dev/null -w '%{http_code}\n' \
    --cacert /certs/ca.crt "$@" \
    https://hub.frontdoor.internal:8080/v1/chat/completions \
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
the listener certificate into the hub's `grid` namespace, and
`start-litellm.sh` to copy litellm's and restart it.

## Addresses

| Cluster | Gateway | Signals |
|---|---|---|
| hub | 10.91.0.183, consumer | 10.91.0.184 |
| site-a | 10.91.0.202, provider | 10.91.0.204 |
| site-b | 10.91.0.222, provider | 10.91.0.224 |

## Teardown

```bash
for c in hub site-a site-b; do kind delete cluster --name "grid-mtls-$c"; done
podman rm -f litellm-mtls-frontdoor litellm-mtls-db && podman network rm grid-mtls-net
rm -rf litellm/certs
```
