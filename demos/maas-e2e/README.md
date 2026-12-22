# MaaS end-to-end: the RHOAI/MaaS 3.7 gateway policy on a Kind cluster

A self-contained demo of the Praxis Policy Engine (PPE) serving the RHOAI/MaaS use cases: a [praxis-ai](https://github.com/praxis-proxy/ai) gateway in front of mock and real inference providers on a Kind cluster, running one policy document that carries all three MaaS slices at once.

**What it proves:**

1. **Reference AuthPolicy equivalence.** One `first_applicable:` credential-precedence group selects one of four identity methods per request — a bearer `sk-oai-` API key, an `x-api-key` header key, a Keycloak JWT (via the `X-Oidc-Token` credential-location convention, so Keycloak-issued and cluster tokens are accepted at the same routes), or a Kubernetes TokenReview — with a chosen-but-invalid credential denying **without fallback**. API keys validate against a mock MaaS API (cached), management paths are closed to API-key callers while TokenReview identities can mint by GET, client-supplied `X-MaaS-*` headers never survive, non-canonical path spellings are denied at both dispatch layers, and every negative case denies with its own code.
2. **Token rate limiting from MaaS Subscriptions.** In-process `ratelimit/limitador` with `unit: tokens`: admission at `ratelimit.llm_input`, settlement at `ratelimit.llm_output`, compound `(subscription, user)` counter keys — the reference `TokenRateLimitPolicy`'s `counters` mapping verbatim — with the reference tier numbers in the document (gold 10k/min + 500k/day, silver 1k/min, free unmetered). 429s carry `Retry-After` and the `X-RateLimit-*` trio; request-count limits (per model route, per caller) run beside them.
3. **Routed provider credentials.** The publisher's routing decision names a credential reference; the PPE fetches the caller's subscription from the mock MaaS API (which reads MaaS Subscription CRs live), narrows the allowed keys, strips the caller's credentials, and binds the one entitlement-selected key after routing. Two callers on the same `llama3.2` route receive different keys (gold binds `llama_premium`, silver `llama_default`), the free tier is refused there, and a keyed proxy in front of ollama-b genuinely enforces the key (401 without it) and fingerprints what arrived — real inference, not an echo.

## How it works

```mermaid
flowchart LR
    caller["Caller (curl / a scenario)<br/>Bearer sk-oai-… or x-api-key<br/>POST /v1/chat/completions {model}"]

    subgraph gw["praxis-ai gateway — ppegw (ns ppe)"]
        m2h["model_to_header<br/>body model → X-Model"]
        ir["intelligent_route (publisher)<br/>model → cluster + Secret reference"]
        pol["policy (PPE binder)<br/>auth (the four-branch group) · authz + fetch/restrict<br/>request-count + token limiters (in-process)<br/>credential bind"]
        prw["path_rewrite<br/>non-inference → /anything/*"]
        lb["load_balancer"]
        m2h --> ir --> pol --> prw --> lb
    end

    maas["mock MaaS API — mock-maas (ns maas)<br/>POST /internal/v1/api-keys/validate<br/>POST /internal/v1/subscriptions/select<br/>per-tier credentials: gold [llama_premium]<br/>silver [llama_default] · free []"]
    kapi[("Kubernetes API server<br/>TokenReview · Subscription CRs · Secret")]
    secret[("Secret ppe/provider-credentials<br/>keys: llama_default / llama_premium<br/>mounted at /run/secrets/ppe")]

    keyed["keyed-ollama proxy (401 without the bound key)<br/>/debug/last fingerprints"]
    ollamab["ollama-b (llama3.2 — real inference)"]
    ollamaa["ollama-a (qwen2.5 — keyless, direct)"]
    mockm["mock-model (mockmodel — deterministic 600-token usage)"]
    httpbin["httpbin (echo)<br/>whoami · management · /v1/models<br/>identity projection only — NO credential leg"]

    caller -->|"model in body"| m2h
    caller -->|"/maas-api/*, /v1/models, /health<br/>(skip_paths → management_cluster)"| gw
    pol -->|"fetch(subscription) → restrict:<br/>allow_credentials: metadata.subscription.credentials"| maas
    pol -.->|"reads the declared values<br/>(the bind sets ONE x-api-key)"| secret
    maas <-->|"live CR read"| kapi
    secret --- kapi
    lb -->|"x-api-key = the bound llama key<br/>(caller's credentials stripped)"| keyed
    keyed --> ollamab
    keyed -.->|"validates the bound key against<br/>the Secret's current values"| secret
    lb -->|"caller's Authorization untouched<br/>(qwen2.5 NOT opted in)"| ollamaa
    lb -->|"nothing bound — the NotRequired path<br/>(mockmodel opted in, keyless)"| mockm
    lb -->|"X-MaaS-* identity projection only"| httpbin
```

Read it as three flows: **credentialed inference** (`llama3.2`: the publisher names the `llama_default` reference, the entitlement picks the tier's key, the PPE binds it, the proxy validates it, ollama-b answers); **keyless inference** (`qwen2.5` untouched by opt-out, `mockmodel` stripped-empty by opt-in); **management** (the skip paths → the httpbin echo; slice 1's identity projection — no provider key ever reaches httpbin).

## Watch it run

The following recording walks the demo end to end: the four-method credential precedence in action, the external-OIDC leg via the `X-Oidc-Token` convention, the entitlement selecting the provider key on real inference behind the keyed proxy, token and request rate limiting keyed on the Subscription tiers, and a key rotation landing on the next bind without a pod restart.

https://github.com/user-attachments/assets/64973607-2085-49ff-9886-c50686a33f00

## Run it

```bash
./run-demo.sh        # cluster + gateway + mocks → smoke → acceptance
```

First run ~25-40 min (the gateway build alone ≈ 9 min; ollama model pulls run in the background), then the acceptance suite ~20-30 min (several 60 s rate-limit windows must expire). `SKIP_ACCEPTANCE=1 ./run-demo.sh` stops after the smoke; `ACCEPTANCE_ONLY="01 06" ./run-demo.sh` runs a subset. The cluster stays up afterwards: `tools/portforward.sh start` gives Mac access (gateway at `localhost:18080`), `tools/down.sh` removes everything.

Re-running `tools/up.sh` is safe: every step is idempotent, and Subscription CRs that already exist are left untouched — an operator's live withdrawal (a phase patched to `Inactive`) survives a rerun. `RESET_SUBSCRIPTIONS=1 tools/up.sh` re-applies the fixture CRs and patches them `Active` again for operators who want the clean demo state.

Each scenario also runs standalone against the live environment:

```bash
scenarios/06-credential-binding.sh
```

### Prerequisites

Podman (machine running; steady state ~6 GiB of the VM), `cargo kind kubectl jq envsubst perl git yq shasum`, and a checkout of [praxis-proxy/ai](https://github.com/praxis-proxy/ai) for the gateway build (`PRAXIS_AI_REPO` if it is not a sibling of this repository; the revision is pinned in `gateway/REV`, Praxis core in `gateway/PRAXIS_REV`). Developed and verified on macOS with the Podman machine; on native-Linux Podman, relax the machine check at the top of `tools/up.sh`. Scripts export `KIND_EXPERIMENTAL_PROVIDER=podman`; in your own shell do the same (and `kubectl --context kind-maas-ppe`). The build applies three small scratch edits to the praxis-ai copy while its `main` lags the released PPE — see `tools/build-gateway.sh`'s header.

### Demo identities

| Key | user | tier / subscription | notes |
|---|---|---|---|
| `sk-oai-gold-alice` / `sk-oai-gold-bob` | alice / bob | gold / `SUBID1` | 10 req/min, 10k tokens/min + 500k/day; binds `llama_premium` |
| `sk-oai-silver-carol` / `sk-oai-silver-dan` | carol / dan | silver / `SUBID2` | 3 req/min, 1k tokens/min; binds `llama_default` |
| `sk-oai-free-eve` / `sk-oai-free-frank` | eve / frank | free / `SUBID3` | unmetered; no provider key (refused on the credentialed route) |
| `sk-oai-revoked` | mallory | — | the mock answers `valid: false` |

Keycloak (realm `maas`, users `<name>`/`<name>-password`) mirrors the same tiers for the JWT leg; `tools/token.sh sa` mints ServiceAccount tokens. `tools/call.sh` is the in-cluster request helper (`tools/call.sh gateway --alice`, `tools/call.sh gateway --carol --chat llama3.2`).

## The use-case map

| # | Scenario | What it shows |
|---|---|---|
| 01 | [api-key-auth](scenarios/01-api-key-auth.sh) | The identity projection (`X-MaaS-*`), the no-fallback 401, the health bypass, spoofed-header rejection, the directory cache |
| 02 | [credential-precedence](scenarios/02-credential-precedence.sh) | The four-branch group: branch selection, step order as precedence, no fallback beside a valid second credential, the strict no-match 401 |
| 03 | [external-oidc](scenarios/03-external-oidc.sh) | Keycloak JWTs at the same routes as cluster tokens via `X-Oidc-Token`; the azp rule; the opts-in edge; the negative fixtures; the metered caveat |
| 04 | [token-review](scenarios/04-token-review.sh) | SA-token flows, wrong audience, mint-by-GET on the management path, the fail-closed POSTs |
| 05 | [management-guards](scenarios/05-management-guards.sh) | The two-layer management deny, path-blind LLM classification, all ten non-canonical spellings, the header-matcher trio |
| 06 | [credential-binding](scenarios/06-credential-binding.sh) | THE HEADLINE: entitlement-selected provider keys bound on real inference; bound / stripped-empty / untouched; the free-tier refusal |
| 07 | [rate-limiting](scenarios/07-rate-limiting.sh) | Request counts and token budgets, per-model isolation, the compound key, both gold windows, reset-on-restart, the fallback charge, SSE-unmetered |
| 08 | [key-rotation](scenarios/08-key-rotation.sh) | Secret rotation reaches the next bind with no pod restart |
| 09 | [composition-gap](scenarios/09-composition-gap.sh) | The one inexpressible shape: a Bearer-Keycloak token beside cluster tokens — and the convention that composes around it |

`tools/acceptance.sh` runs all nine plus two offline checks (the config pair loads; the no-publisher refusal).

## Honest limits

- **The composition gap.** The real-world `Bearer eyJ…` ambiguity is inexpressible in the PPE's conditional group: Keycloak JWTs and cluster tokens are indistinguishable at the condition level, the group is deliberately no-fallback, and the JWT resolver denies where the lookup resolvers decline. The demo composes via the `X-Oidc-Token` credential-location convention — a documented workaround, parity-grounded in the reference AuthPolicy's own arbitrary-credential-location support. The upstream fix is an issuer-aware condition attribute: [praxis-proxy/policy#484](https://github.com/praxis-proxy/policy/issues/484) (open at the time of writing, referenced not used). If it merges, the convention dissolves.
- **Plain-HTTP issuer.** The Keycloak realm pins `http://…` as `iss`, so the JWT resolver sets `insecure_http: true` — with a plain-HTTP issuer, the in-cluster network is part of the JWT trust root. Production uses an HTTPS issuer and drops the flag.
- **Forwarded credentials.** Routes the TokenReview and JWT resolvers serve forward the caller's `Authorization`/`x-oidc-token` upstream unstripped (Authorino parity — the reference forwards them too), and the load warns about it. A deployment that must not leak them adds them to `assertions.request.strip`.
- **The ref↔secret pairing limit.** The engine cannot audit that a mapping row's reference and secret name the same credential (one `credential_reference_unpaired` load warning per row). Production should mount the Secret at `<secret>/<key>` paths so the warning discriminates; this demo's flat mount makes it informational.
- **SSE streams never settle a token budget** — uncharged, bounded only by the enforced `max_tokens` cap and the request limiter. Upstream-worthy; scenario 07 asserts the gap.
- **In-process counters reset on restart.** The honest persistence semantics; the Redis-backed shared counters are the adopter path for cross-replica persistence.
- **Caller-controlled usage in the mock.** `mock-model` reads usage from the client-supplied `X-Mock-Usage-Total` header by design, so the token flows exercise the mechanism against a cooperating upstream, not enforceability against a hostile caller.
- **The mock fails closed; its fixture mode is exclusive.** When the mock MaaS API cannot read the Kubernetes API, its subscription callout answers 503 and the gateway denies (`on_error: fail`) — the mock distinguishes an unavailable authority from an affirmative grant. `MAAS_FIXTURE_FALLBACK=1` (never set by the demo) is a fixture-ONLY mode: the static table becomes the entire authority and the mock never reads the cluster. The deployment is either live+fail-closed or fixture-only — never a live/fixture hybrid that could answer a withdrawn grant from the fixtures during an outage.
- **The keyed proxy enforces the routed path; the shipped policies close the raw one.** `config/manifests/network-policies.yaml` restricts ollama-b's ingress to the keyed-ollama pods and ollama-a's to the gateway pods — and kindnet in the current kindest/node image enforces them (verified live: with the policies applied a toolbox pod cannot reach either raw Service; with them deleted it can), so the raw ollama Services are unreachable from pods other than the gateway and the keyed proxy, and direct `tools/call.sh ollama-a`/`ollama-b` calls from the toolbox are blocked. The localhost `FORWARD_PROVIDERS=1` port-forwards still work (port-forward traffic enters from the node, which the policies do not cover). On any policy-capable CNI an adopter runs, the same shape closes the raw path exactly as written.
- **Deliberately local-only.** The unauthenticated metrics listener (`0.0.0.0:9902` inside the gateway pod), the Keycloak realm's `admin`/`admin` console user, the `insecure_options` relaxations and the plain-HTTP mocks are demo conveniences — all reachable only inside the cluster or through the localhost port-forwards, never a public interface.
- **The bare 500.** A request matching no candidate and no skip path gets an empty 500 from the load balancer (no cluster) — fail-closed by exhaustion, and the PPE gate still runs first (an unauthenticated probe gets its proper 401).

## The Kuadrant head-to-head, described

The use cases were derived from the reference MaaS AuthPolicy and validated against Kuadrant/Authorino while this demo was being built. The comparison is deliberately **not deployed here** — [docs/kuadrant.md](docs/kuadrant.md) records the reference AuthPolicy and TokenRateLimitPolicy, the construct-by-construct mapping onto this demo's config, and the named live divergences a replayer would see (the composition gap, the wrong-audience layer difference, the path-canonicalization row where the PPE config is the stricter side).

## How this demo was made

The configuration and environment were produced and reviewed by a multi-agent AI factory: specialized roles (analyst/spec, operator/config, infra/environment, e2e tester, scribe, reviewers) with strict separation — the author of a change never approved it — running independent review passes over security, hygiene and optimisation, each verified adversarially against the running system rather than against the author's claims. Different LLMs served the different roles. Every behaviour claimed above was checked against the live cluster, and the deviations that stood in for missing upstream features (a lab router publisher, an external rate-limit service) were retired as the real features landed — the final demo runs only stock components. Two honest records remain: the praxis-ai staleness edits in the build (self-retiring when its `main` catches up to the released PPE) and the composition-gap workaround documented above.

## Files

| Path | What it is |
|---|---|
| `run-demo.sh` | Bring up, port-forwards, smoke, acceptance |
| `config/ppe.yaml` | The PPE policy document — all three slices |
| `config/praxis.yaml` | The praxis-ai gateway host config (the filter chain) |
| `config/manifests/` | The cluster resources: Subscription CRD + CRs, RBAC, the deployments, the provider-ingress NetworkPolicies |
| `services/` | The mock MaaS API, mock-model, the keyed proxy, the fixture data |
| `gateway/` | The Containerfile and the pinned revisions (`REV`, `PRAXIS_REV`) |
| `tools/` | Bring-up, build, deploy, smoke, acceptance, call/token/rotate helpers |
| `scenarios/` | The nine use-case flows |
| `docs/kuadrant.md` | The head-to-head, described (not deployed) |

All credentials in this demo are fake and public. Everything the scripts write at runtime lands under `work/` (gitignored).

