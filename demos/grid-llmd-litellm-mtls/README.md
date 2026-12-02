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
| hub | litellm, cert-manager with both CAs, the operator, and the consumer gateway |
| site-a, site-b | the operator, a provider gateway, and llm-d with its own serving gateway |

Two CAs run on the hub, each for one kind of hop. Neither one's certificates are
valid where the other's are expected.

| CA | Issues | Secures |
|---|---|---|
| Front door CA | litellm's client certificate, the consumer's listener certificate | litellm to the consumer gateway |
| Grid CA | one identity each for the hub and the sites | the hub to a site, and the signals pull |

A request takes these steps:

1. The caller sends a virtual key to litellm, which checks it against its key
   store. This is the only place a caller credential is checked.
2. litellm opens mTLS to the consumer gateway at `consumer-gateway.grid.svc`.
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

kubectl, helm, kind, podman and git. The hub's consumer gateway needs the
`praxis-gateway` chart's `auth.mode: client-certificate`, which grid added in
34945509, after v0.3.2. Grid v0.3.3 and later carry it. The images are Grid
v0.3.2.

The clusters, network and addresses (`grid-mtls-*`, `grid-mtls-net`,
`10.91.0.0/24`) are separate from the plain demo, so both can run at once.

## Install

```bash
./up.sh
./litellm/start-litellm.sh
```

`up.sh` clones grid into `~/.cache/grid-llmd-litellm-mtls/grid` and checks out
`GRID_REF`, 34945509 by default, for its charts. Set `GRID_REF` to a later
commit or release, `GRID_REF=v0.3.3` for example, or point `GRID_REPO` at your
own checkout. Either way `up.sh` stops before it creates anything when the
checkout lacks 34945509.

kind on rootless podman needs delegated cgroups. Without `Delegate=yes` set for
the user service, run `up.sh` inside a delegated scope:

```bash
systemd-run --user --scope -p Delegate=yes -- ./up.sh
```

**The front door CA.** [`frontdoor-ca.yaml`](frontdoor-ca.yaml) roots it with a
self-signed ClusterIssuer and serves it as the `frontdoor-ca` ClusterIssuer,
whose key lives in the `cert-manager` namespace. It issues two certificates
straight into the namespaces that use them, so nothing is copied:

| Certificate | Namespace | Names | Usage |
|---|---|---|---|
| `litellm-client` | `litellm` | `litellm` | client auth |
| `consumer-listener` | `grid` | `consumer-gateway.grid.svc`, `hub.frontdoor.internal` | server auth |

**The serving sites.** A site runs no consumer, so its GridNetwork lists the
provider gateway under `consumerGateways`. That entry is where the operator
writes the provider file. Each site's signals Service has its own address with
`Local` traffic policy, so a peer keeps its source address and the operator's
default per-source handshake cap applies.

## The consumer gateway

The hub's consumer values turn on the client-certificate mode and the listener
certificate:

```yaml
praxisConfig:
  render:
    auth:
      mode: client-certificate
      clientCertificate:
        caSecretName: consumer-listener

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

The listener Secret's `ca.crt` is the front door CA that issued it, so the
consumer checks callers against it with no separate bundle. The listener admits
any certificate the front door CA signs, which is why that CA signs only this
hop. The chart refuses the Grid CA Secrets as `caSecretName`.
With the mode set, it no longer asks for `allowUnauthenticatedExposure` on the
LoadBalancer Service, because the listener authenticates every connection
itself. The gateway still mounts its Grid identity for the hop to the sites.

The filter settings follow the single-cluster production config: a 64 MiB
response limit, and prefix affinity with no exploration and 1,048,576 entries
per pool.

## The front door

litellm and its Postgres run in the hub's `litellm` namespace
([`litellm/litellm.yaml`](litellm/litellm.yaml)). `start-litellm.sh` creates the
key Secret, applies the manifests and mints a caller key. The pod mounts the
`litellm-client` Secret, and three settings make litellm present it:

| Setting | Why |
|---|---|
| `SSL_CERTIFICATE=/certs/tls-combined.pem` | the certificate and key in one PEM, which cert-manager writes as `tls-combined.pem` |
| `SSL_VERIFY=/certs/ca.crt` | the front door CA, which signs the consumer listener |
| `DISABLE_AIOHTTP_TRANSPORT=True` | the default aiohttp transport does not carry a client certificate; httpx does |

The model entry uses `hosted_vllm/`, not `openai/`. litellm's openai provider
builds its own HTTP client and does not present `SSL_CERTIFICATE`, while
`hosted_vllm` goes through litellm's shared client, which does. The entry dials
`https://consumer-gateway.grid.svc:8080/v1`.

## Verify

The podman network is not reachable from the host, so forward litellm's port:

```bash
kubectl --context kind-grid-mtls-hub -n litellm port-forward service/litellm 4000:4000 &
curl -si http://127.0.0.1:4000/v1/chat/completions \
  -H "Authorization: Bearer $CALLER_KEY" \
  -H 'Content-Type: application/json' \
  -d '{"model":"Qwen/Qwen3-0.6B","messages":[{"role":"user","content":"hello"}]}'
```

litellm returns the upstream headers prefixed `llm_provider-`.
`llm_provider-x-grid-site` names the site that served the request, and
`llm_provider-via` shows two `1.1 praxis` hops: the hub consumer and the site's
provider gateway.

The rest checks that nothing else gets in, from outside the hub. Take the front
door CA and litellm's certificate from the hub, then run curl in a container on
the demo network:

```bash
CERTS=$(mktemp -d)
kubectl --context kind-grid-mtls-hub -n litellm get secret litellm-client \
  -o go-template='{{index .data "ca.crt"}}' | base64 -d > "$CERTS/ca.crt"
kubectl --context kind-grid-mtls-hub -n litellm get secret litellm-client \
  -o go-template='{{index .data "tls-combined.pem"}}' | base64 -d > "$CERTS/client.pem"
chmod 600 "$CERTS/client.pem"

probe() {
  podman run --rm --network grid-mtls-net \
    --add-host hub.frontdoor.internal:10.91.0.183 \
    --userns=keep-id:uid=100,gid=101 \
    -v "$CERTS:/certs:ro,Z" \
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
done > "$CERTS/site-b.pem"
chmod 600 "$CERTS/site-b.pem"
probe --cert /certs/site-b.pem
rm -rf "$CERTS"
```

## Renewal

The front door certificates last 30 days, and cert-manager renews them 10 days
before expiry, in place. The consumer gateway watches its listener certificate
and CA files and reloads them. litellm reads its certificate when it starts, so
restart it after a renewal:

```bash
kubectl --context kind-grid-mtls-hub -n litellm rollout restart deployment/litellm
```

## Addresses

| Cluster | Gateway | Signals |
|---|---|---|
| hub | 10.91.0.183, consumer | 10.91.0.184 |
| site-a | 10.91.0.202, provider | 10.91.0.204 |
| site-b | 10.91.0.222, provider | 10.91.0.224 |

## Teardown

```bash
for c in hub site-a site-b; do kind delete cluster --name "grid-mtls-$c"; done
podman network rm grid-mtls-net
```
