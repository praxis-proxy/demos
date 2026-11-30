# External metadata in policy decisions

A credential says who is calling. It does not say whether the account behind it
is still in good standing. This demo has the Praxis Policy Engine (PPE) fetch
that answer from an HTTP service while it evaluates the policy, using the
builtin `metadata/http` source, and decide on it with predicates and CEL.

The same valid API key is allowed, refused, or refused a few seconds after a
suspension, depending on live state the gateway does not own. When that state
cannot be fetched, the request is denied.

> `metadata/http` is merged in
> [praxis-proxy/policy](https://github.com/praxis-proxy/policy) but not yet in a
> published release. The gateway is built from pinned commits of Praxis and the
> policy engine; see [Build](#build).

## How it works

```text
caller ── Authorization: Bearer acct-alice-demo
  │
  ▼
Praxis gateway (:8097), policy filter
  1. identity/api-key     resolves subject.id = alice
  2. fetch(account)  ───▶ account service (:9130)
                          GET /v1/accounts/alice, with the gateway's own token
                     ◀─── {"active": true, "tier": "gold"}
  3. require(metadata.account.active)
  4. cel: metadata.account.tier == 'gold'
  5. assert x-account-tier from metadata.account.tier, strip Authorization
  │
  ▼
reports API (:9131)       reached only by allowed requests
```

The policy steps, from [config/policy.yaml](config/policy.yaml):

```yaml
authorization:
  pre_invocation:
    - "require(authenticated)"
    - "fetch(account)"
    - "require(metadata.account.active)"
    - cel: { expr: "metadata.account.tier == 'gold'" }
```

Where each fact comes from:

| Fact | Trusted source | Not trusted |
|---|---|---|
| Who is calling (`subject.id`) | The API key, matched by digest | Any caller-supplied header |
| Account standing and tier | The account service, over the gateway's own credential | The caller's `x-account-tier` header |
| Which service is asked | Scheme, host and port fixed in the policy | The request, which fills one encoded path segment |
| Whether a private address may be reached | The host's `praxis.yaml` | The policy document |

## Run it

```bash
./run-demo.sh          # all scenarios
./run-demo.sh 01 05    # the named ones
```

Needs a Rust toolchain through `rustup`, `curl`, `jq`, and Python 3, with
loopback ports 8097, 9130 and 9131 free. No Docker: the two mock services are
one standard-library Python script. Praxis refuses to run as root.

The script builds the gateway, starts the services, runs the scenarios and stops
everything. It exits non-zero if any claim fails. Both services record what they
receive, so a scenario checks that a denied request never reached the API rather
than trusting the status code.

## Scenarios

| # | Scenario | Result |
|---|---|---|
| 01 | Alice: active, gold, claims `x-account-tier: platinum` | 200. The API sees `gold` and never sees the API key |
| 02 | Alice again, then Carol | Alice's repeat makes no second lookup. Carol is not answered from Alice's entry |
| 03 | Bob: suspended | 403 from the predicate |
| 04 | Carol: active, free tier | 403 from CEL |
| 05 | Alice is suspended between requests | Served until the 5s cache TTL, then 403, with the same key and no policy reload. Served again once reinstated |
| 06 | No API key | 401 before any lookup |
| 07 | The source hangs | 403 `metadata.timeout` at about 1.2s, after three attempts |
| 08 | The gateway's own token is wrong | 403 `metadata.auth_failed` |
| 09 | Private destinations are not permitted | 403 `metadata.rejected_destination`; the source is never contacted |
| 10 | The source is down | 403 `metadata.upstream_error` |

Scenario 05 also shows the tradeoff the cache makes: `ttl_seconds` is how long a
suspension can go unnoticed.

## What the operator sees

Each completed callout writes one audit event to `out/gateway.log`. It carries
the outcome and whether the cache answered, and no fetched values:

```json
{"accepted_status":200,"authority":"localhost:9130","cache":"hit","cache_key_exemptions":0,"credential_interpolation":false,"instance":"account","rejected_key_count":0,"response_node_count":3,"outcome":"success","schema_version":1,"stale":false}
```

## Build

[gateway/Cargo.toml](gateway/Cargo.toml) depends on the stock Praxis server at a
pinned commit of `main`. That commit asks for `praxis-policy` 0.7.0 from
crates.io, and `[patch.crates-io]` replaces every engine crate with one pinned
commit of policy `main`. No Praxis source is changed.

When Praxis depends on a release that includes `metadata/http`, replace the git
dependencies with the published crates and delete the patch section.

## Limits

- **Loopback.** The source runs on localhost, so `praxis.yaml` sets
  `allow_private_idp: true`, which permits every private destination. For a
  source on a private network, list its host under `trusted_private_endpoints`
  instead; that does not cover loopback.
- **Plaintext.** The callout uses `insecure_http: true`. Use HTTPS outside a
  local demo.
- **Secret rotation.** Praxis registers only the `env` secret provider, so
  changing the source credential means restarting the gateway.
- **Plain HTTP only.** The demo has no MCP tool routes.
- **Demo keys.** Anyone can use the keys in [config/keys.yaml](config/keys.yaml).

## Files

| Path | What it is |
|---|---|
| `run-demo.sh` | Build, start, run the scenarios, stop |
| `config/policy.yaml` | Identity, the metadata source, and the policy |
| `config/praxis.yaml` | Listener, filter chain, upstream |
| `config/keys.yaml` | API key digests |
| `gateway/` | The Praxis server, built with the patched engine |
| `services/services.py` | Mock account service and reports API |
| `scenarios/` | 01-10 and their shared helpers |
| `tools/` | Start and stop the gateway and the services |
