# Provider credential injection

The router knows which provider a request goes to. The metering service knows
which of that provider's keys this caller is entitled to. Neither of them should
hold the key.

In this demo the Praxis Policy Engine (PPE) puts the key on the request. During
authorization it fetches the caller's entitlement and narrows the keys the
caller may use. After routing, it binds the one key that is both allowed and
right for the chosen provider. Two callers asking for the same model, on the
same route, get different OpenAI keys. Every unclear case is refused, and the
default key is never used as a fallback.

This is the design from
[praxis-proxy/policy#380](https://github.com/praxis-proxy/policy/issues/380),
built in praxis-proxy/policy#446, praxis-proxy/praxis#1801 and
praxis-proxy/ai#2500.

> praxis-proxy/ai#2500 is not merged yet. The gateway is the stock `praxis-ai`
> server built from that PR's head; see [Build](#build).

## How it works

```text
caller ── Authorization: Bearer ent-alice-demo, {"model": "gpt-4o"}
  │
  ▼
praxis-ai gateway (:8098)
  model_to_header       body model -> X-Model
  intelligent_route     gpt-4o -> cluster openai, Secret grid/openai-provider/token
  policy                while the body is read, before the router runs:
                          identity/api-key       subject.id = alice
                          fetch(entitlement) ──▶ metering (:9140)
                                             ◀── {"credentials": ["openai_daybreak", ...]}
                          restrict               allow only those keys
                          strip                  the caller's Authorization, x-api-key
                        after the router:
                          bind                   reference -> declared secret, still
                                                 allowed, right cluster and format
                                                 -> Authorization: Bearer <Daybreak key>
  load_balancer
  │
  ├─▶ OpenAI mock (:9141)       Authorization: Bearer <key>
  ├─▶ Anthropic mock (:9142)    x-api-key: <key>
  └─▶ local model mock (:9143)  no key
```

The router publishes a route decision: the cluster, and the Kubernetes Secret
reference that provider needs. It names a reference, never a key, and knows
nothing about entitlements. PPE maps the reference to declared secrets, from
[config/policy.yaml](config/policy.yaml):

```yaml
global:
  assertions:
    request:
      credential:
        mapping:
          - ref: { kubernetes_secret: { name: openai-provider, namespace: grid, key: token } }
            secret: openai_default
            clusters: [openai]
            present: bearer
          - ref: { kubernetes_secret: { name: openai-provider, namespace: grid, key: token } }
            secret: openai_daybreak
            clusters: [openai]
            present: bearer
          - ref: { kubernetes_secret: { name: anthropic-provider, namespace: grid, key: api-key } }
            secret: anthropic_default
            clusters: [anthropic]
            present: { api_key: x-api-key }
  defaults:
    llm:
      authorization:
        pre_invocation:
          - "require(authenticated)"
          - "fetch(entitlement)"
          - "require(metadata.entitlement.hasAccess)"
          - restrict: { allow_credentials: metadata.entitlement.credentials }

routes:
  - llm: "gpt-*"
    assertions: { request: { credential: { allow: [openai_default, openai_daybreak] } } }
  - llm: "claude-*"
    assertions: { request: { credential: { allow: [anthropic_default] } } }
  - llm: "granite-*"
    assertions: { request: { credential: { allow: [], allow_uncredentialed: true } } }
```

Two rows share the OpenAI reference. A key binds only when exactly one row
for the reference is still allowed, so the entitlement chooses between them.

Where each fact comes from:

| Fact | Trusted source | Not trusted |
|---|---|---|
| Who is calling | The API key, matched by digest | Any caller-supplied header |
| Which provider | The router's route decision | The caller, who names only a model |
| Which keys the caller may use | The metering service, over the gateway's own credential | The caller's request |
| Which keys a route may use | `allow:` in the policy | The router or metering, which can only narrow it |
| The key itself | The mounted secret file | Everything else: no filter, router or plugin sees it |

### The metering response

Metering returns the declared secret names, one per provider:

```json
{"hasAccess": true,
 "credentials": ["openai_daybreak", "anthropic_default"],
 "providerKeyAliases": {"openai": "openai_daybreak", "anthropic": "anthropic_default"}}
```

- **Return the secret's name.** `openai_daybreak`, not `daybreak` (scenario 04).
- **Return the default key explicitly.** A caller with no OpenAI key is refused,
  not given the default (scenario 03).
- **One key per provider.** With two OpenAI keys allowed, PPE does not choose
  (scenario 05).

The main policy reads the flat `credentials` list once, for every `llm:`
route. That also covers a route that can reach several providers: the narrowing
applies to whichever provider the router picks.

The per-provider shape, `providerKeyAliases`, works too.
[config/policy-per-provider.yaml](config/policy-per-provider.yaml) narrows
each provider family's route to its own alias:

```yaml
routes:
  - llm: "gpt-*"
    assertions: { request: { credential: { allow: [openai_default, openai_daybreak] } } }
    authorization:
      pre_invocation:
        - restrict: { allow_credentials: metadata.entitlement.providerKeyAliases.openai }
```

Use it when the entitlement service already keeps a per-provider map and each
route reaches one provider. Scenario 12 runs it.

## Run it

```bash
./run-demo.sh          # all scenarios
./run-demo.sh 01 09    # the named ones
```

Needs a Rust toolchain through `rustup`, `curl`, `jq`, `shasum` and Python 3,
with loopback ports 8098 and 9140-9143 free. No Docker, Kubernetes or Vault. The
mock services are one standard-library Python script. Praxis refuses to run as
root.

The script builds the gateway, starts the services, runs the scenarios and
stops everything. It exits non-zero if any claim fails. Every service records
what it receives, so a scenario checks that a refused request never reached a
provider rather than trusting the status code. Providers record a digest of the
key they got, not the key.

## Scenarios

| # | Scenario | Result |
|---|---|---|
| 01 | Alice asks for `gpt-4o`, then `claude-sonnet`, sending her own `x-api-key` | OpenAI gets `Bearer <Daybreak key>`, Anthropic gets `x-api-key: <Anthropic key>`. The caller's key reaches neither |
| 02 | Alice (Daybreak) and Bob (default) ask for `gpt-4o` | Same route, router, candidate and reference. Different OpenAI keys |
| 03 | Carol has no OpenAI key | 403 `credential.reference_not_allowed`. No provider is called, and the router does not move her to Anthropic. Her Anthropic key still works |
| 04 | Erin's entitlement says `daybreak` | 403 `credential.reference_not_allowed`: an alias must be the secret's name |
| 05 | Dave is entitled to both OpenAI keys | 503 `credential.reference_ambiguous` |
| 06 | `legacy-model` names a Secret the policy does not declare, whose file is under the mount | 503 `credential.reference_undeclared`. A reference is never a path |
| 07 | `granite-local` needs no key | 200. The caller's credentials are removed and nothing is set |
| 08 | Alice's Daybreak entitlement is revoked at metering | Daybreak until the 5s cache TTL, then the default key. No reload |
| 09 | The Daybreak key file is replaced | The next requests carry the new key. Same process, same policy generation |
| 10 | Metering is down; Frank has `hasAccess: false` | 403 `metadata.upstream_error`; 403 from `require`. No provider is called |
| 11 | The chain also has praxis-ai's `credential_inject` | The gateway refuses to start: one pipeline has one credential owner |
| 12 | 02 and 03 again, with the per-provider policy | The same results |
| 13 | The audit trail | One line per bind, allowed or refused. No key, token or caller API key anywhere in the log |

403 means the policy refused this caller (03, 04). 503 means the
configuration and the routing decision do not fit together (05, 06).

## What the operator sees

Each bind writes one line to `out/gateway.log`, with the secret's name and
never its value:

```text
INFO policy.filter: routed provider credential outcome=credential.bound generation=5
  router="intelligent_route" cluster="openai" candidate="inference_model/gpt-4o/site-a/openai"
  reference="kubernetes_secret grid/openai-provider/token" secret="openai_daybreak"
  provider_kind="file" provider_ref="daybreak/openai-provider/token"
```

A refusal carries the code as its outcome. That is enough to check a canary
from logs ("are Daybreak users getting the Daybreak key?"). A metric for it is
praxis-proxy/praxis#1802.

`generation` counts policy loads. A rotated key does not change it.

## Rotation

The `policy` filter re-reads file secrets on a timer and soon after a file under
the provider's directory changes, from [config/praxis.yaml](config/praxis.yaml):

```yaml
- filter: policy
  config_path: ./config/policy.yaml
  secrets:
    refresh_interval_secs: 5   # 60 by default, 5 to 86400
    watch_files: true          # on by default
```

A request that has already bound a key keeps it. Only later binds see the new
value. praxis-proxy/praxis#1801 tests that case: it needs a request held open
across a refresh, which a shell demo cannot show reliably.

## Migrating from `credential_inject`

praxis-ai's `credential_inject` filter keeps its own credential table and, with
`projected_credential_mount_base`, resolves any reference the router names from
the mount. Scenario 06 shows what PPE does instead. Move each entry into the
`mapping` table, add `allow:` to each route, then remove the filter: scenario 11
shows that a chain with both does not load. The field-by-field table is in the
PPE guide,
[Provider credentials](https://github.com/praxis-proxy/policy/blob/main/docs/content/guides/provider-credentials.md#migrate-from-credential_inject).

## Build

`tools/gateway.sh build` installs the `praxis-ai` server at the commit in
[gateway/REV](gateway/REV), the head of praxis-proxy/ai#2500 on the
`araujof/praxis-ai` fork:

```bash
cargo install --locked --git https://github.com/araujof/praxis-ai --rev "$(cat gateway/REV)" \
  praxis-ai-proxy --bin praxis-ai --root gateway
```

That commit's `Cargo.lock` takes Praxis from `main`, where praxis-proxy/praxis#1801
landed, and the policy engine from `main`, where praxis-proxy/policy#446 landed.
When #2500 merges, point `REV` and the URL at praxis-proxy/ai.

## Limits

- **Loopback.** Metering runs on localhost, so `praxis.yaml` sets
  `allow_private_idp: true`, which permits every private destination. For a
  service on a private network, list it under `trusted_private_endpoints`.
- **Plaintext.** The callout uses `insecure_http: true`. Use HTTPS outside a
  local demo.
- **No metric yet.** Logs only, until praxis-proxy/praxis#1802.
- **No `credential_bind:` steps.** PPE can ask plugins at bind time, for
  example for a per-provider quota, but ships none, and the stock server
  registers none.
- **Configuration faults not shown.** A row whose `clusters:` omit the router's
  cluster refuses with `credential.destination_not_allowed`, and a router and
  row that disagree on bearer or API key refuse with
  `credential.strategy_mismatch`. Both are 503.
- **FIPS.** FIPS builds of praxis-ai have no `policy` filter yet and keep
  `credential_inject`.
- **Demo keys.** Everything under `config/secrets` and `config/keys.yaml` is
  fake and public.

## Files

| Path | What it is |
|---|---|
| `run-demo.sh` | Build, start, run the scenarios, stop |
| `config/policy.yaml` | Identity, the entitlement source, the credential table and the policy |
| `config/policy-per-provider.yaml` | The same, narrowing with per-provider aliases |
| `config/praxis.yaml` | Listener, filter chain, routes and upstreams |
| `config/praxis-per-provider.yaml` | The same chain with the per-provider policy |
| `config/praxis-with-credential-inject.yaml` | The chain plus `credential_inject`, which does not load |
| `config/keys.yaml` | Caller API key digests |
| `config/secrets/` | Fake provider keys. Copied to `out/secrets` on each start |
| `gateway/REV` | The praxis-ai commit to build |
| `services/services.py` | Mock metering service and providers |
| `scenarios/` | 01-13 and their shared helpers |
| `tools/` | Build, start and stop the gateway and the services |
