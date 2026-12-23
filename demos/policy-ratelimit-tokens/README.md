# Rate-limit an agent's token consumption

> **Experimental.** This blueprint uses the experimental `ratelimit/limitador`
> plugin (PPE, embedded in-memory Limitador) in its token mode
> (`unit: tokens`). It is gated behind the `policy-experimental-ratelimit` build
> feature and is **not** part of a stable support surface. Counters are in-memory,
> per-instance, and per-replica: they reset on restart and are not shared across
> replicas. The budget is best-effort, not a hard ceiling (see
> [Known limitations](#known-limitations)).

**Audience.** Platform operators evaluating PPE who run AI agents against shared
models and need to cap what each agent consumes in the unit the provider bills:
tokens.

**Problem.** A request count is a poor proxy for consumption: one long completion can
cost as much as hundreds of short ones. A cap enforced inside the model means the call
already ran, and a header the agent sets is spoofable. Operators want a token budget
decided *in policy*, keyed to the agent's *verified* identity and the model it calls,
checked *before* the model runs, and charged with what the model *actually reported*.

**What this demonstrates.** Agents call shared models through the gateway. The
`ratelimit/limitador` plugin checks a budget at `ratelimit.llm_input` and charges the
`usage` the model reports at `ratelimit.llm_output`. One limiter carries two limits: a
**per-agent, per-model** budget keyed on the verified `subject.id` and the model, and a
budget **shared by all agents** on one model. An over-budget call is denied with a plain
HTTP `429` plus the draft-03 rate-limit headers, and the model never runs for it.

**Visible result.** `agent-blue` spends its token budget and is denied with a `429`
(the model fixture's receipts show nothing was dispatched). `agent-green` keeps its own
budget, and `agent-blue` keeps a separate one on another model. Together the two agents
fill the shared budget on one model, so a further call is denied even though the caller's
own budget has room, and the `X-RateLimit-Limit` header shows which limit denied it. A
response that reports no usage is still charged, a failed call costs nothing, and a call
with no verified identity never reaches a counter.

## What it shows

Every step is asserted by `run-demo.sh`. The per-agent budget is **90 tokens per 600
seconds** per (agent, model); `small` also has a shared budget of **150**.

1. **Accounting in tokens.** `agent-blue` makes three calls on `small`; the model
   reports 20, 30, and 40 tokens. The budget used goes up by what was reported, not by
   one per call: 20, 50, 90 of 90.
2. **Admission gate.** The next call is denied with `ratelimit.exceeded` as an HTTP
   `429`, with `Retry-After`, `X-RateLimit-Limit`, `X-RateLimit-Remaining` (`0`), and
   `X-RateLimit-Reset`. The model served nothing for it. Admitted responses carry none of
   the `X-RateLimit-*` headers.
3. **Per-agent, per-model budgets.** While `agent-blue` is throttled on `small`,
   `agent-green` is served against its own budget there. `agent-blue`, exhausted on
   `small`, is still served on `large`, against that model's own budget.
4. **Shared model limit.** `small`'s shared budget holds `agent-blue`'s 90 and
   `agent-green`'s tokens. Once it is full, `agent-green` is denied although its own
   budget has room. The `429` leads with `X-RateLimit-Limit: 150`, where step 2's led
   with `90`, so the headers show which limit bound. Another model is unaffected.
5. **Missing usage.** A completion that reports no usage, or zero, is charged the fixed
   `missing_usage_charge` (40), so omitting the report cannot make a call free. Here
   40 + 40 + 10 spends the whole budget and the next call is denied.
6. **Uncharged outcomes.** An upstream failure (the model answers 500) and a request
   denied before the model runs spend no budget: three 30-token calls still fit, and the
   fourth is denied at exactly 90.
7. **Best-effort budget.** The check reads what is already committed, not what a response
   will report. A call admitted at 80 of 90 finishes at 160, and only then is the next
   call denied. `max` is not a hard ceiling.
8. **Trust basis.** A call with no credential, or a valid token with no subject, is
   stopped at the identity gate with a `401`. It is never counted against a budget and
   never sent to the model, even on a model whose shared budget is spent (it gets a
   `401`, not a `429`).

## Topology / What runs where

Praxis builds and runs on the **host**; the two stateless sidecars run in
**docker-compose**. Ports are published to the host, and differ from the
`ratelimit-agents-requests` demo's so both can run side by side.

```
  agent ──Authorization: Bearer <jwt>──▶  Praxis gateway (host :8096)
                                            │  policy filter
                                            │   • identity/jwt        → subject.id
                                            │   • ratelimit/limitador → check, then charge tokens
                                            ▼
                                          mock-model  (compose, :9101)
                                            reports programmed usage; counts what it served

  jwt-issuer  (compose, static JWKS, :8889) ◀── policy filter fetches the JWKS to verify tokens
```

- **Praxis gateway**: core `praxis`, built from source at a pinned commit (see
  [Prerequisites](#prerequisites)), on `:8096`. The `policy` filter runs with
  `body_access: read_write`, because the limiter reads `usage` from the buffered
  response; under the default `read_only` a token limiter refuses to load.
- **mock-model** (`mock-model.py`, `:9101`): a deterministic stand-in for a shared LLM.
  It reports the token usage the request programs with the demo-only
  `X-Mock-Total-Tokens` header (a number, `0`, or `none`), and fails on `X-Mock-Status`.
  It records a receipt per request it served, in total and per model (`/__count`), so a
  denied call is provably never dispatched. **Those headers are test input to this
  fixture only**: the gateway never reads them and they are never a limit key. The agent
  does not choose them either; the script and the recording supply them so the budget
  runs out where the walkthrough needs it.
- **jwt-issuer** (`jwt-issuer.py`, `:8889`): serves only the public `jwks.json`. Agent
  tokens are minted offline from a local RSA key by `jwt/generate.sh`.

### Trusted source of each fact

| Fact the policy depends on | Trusted source | Not trusted |
| --- | --- | --- |
| Which agent is calling (`subject.id`) | Signed JWT `sub`, verified against the issuer JWKS | any caller-supplied header |
| Which model is called (`llm.model.id`) | The model the gateway parsed from the request body | the `X-Mock-*` headers |
| Tokens spent by a call | The `usage` in the model's response, buffered by the gateway | the caller; the request |
| Which limits apply | The policy document's `routes:` and `limits:` | the request's headers or body |

## Prerequisites

- `docker` (with `docker compose`), `cargo` and a Rust toolchain, `python3`, `openssl`,
  `curl`, `jq`. For the recording also `tmux`, `asciinema` (installed into a venv), and
  `agg` for a GIF.
- Pinned components (see `build-praxis.sh`):
  - Praxis core at commit `326995a` on `main`. It contains `ratelimit.llm_output`
    dispatch ([praxis#1852](https://github.com/praxis-proxy/praxis/pull/1852)) and the
    `429` rate-limit headers ([praxis#1795](https://github.com/praxis-proxy/praxis/pull/1795)).
    Both merged after the `v0.9.0-beta` release and no tag contains them yet; replace the
    pin with a release once one does.
  - PPE commit `f66eb93` on its `main`, pinned by core's `Cargo.lock` and reproduced by
    building with `--locked`. It includes token accounting
    ([policy#417](https://github.com/praxis-proxy/policy/pull/417)) and is contained in
    PPE `v0.9.0`.
  - Only core `praxis` is needed: the binary ships the server, and no Praxis AI build is
    involved.
- No commercial IdP required; identity is a local static JWKS fixture.

> **Build note.** The rate limiter contains Limitador's panic on a bad CEL condition via
> `catch_unwind`, so it refuses to load on a `panic = "abort"` build. `build-praxis.sh`
> builds with `panic = "unwind"`.

## Quick start

```bash
# From this directory. First run clones and builds the gateway (~3-5 min cold).
./run-demo.sh
```

`run-demo.sh` mints the agent tokens, starts the JWKS issuer and the mock model, builds
and launches the gateway, runs the eight steps, and exits nonzero if any outcome is
unexpected. Each step prints the **Spent so far** line:

```
Spent so far: 50 tokens (56% of budget) — agent-blue on small, derived from reported usage
```

The gateway does not expose its counters, so **that figure is derived**: the script
sums the `usage` of every admitted response, per agent and model, and adds the fixed
charge for a response that reported none. That sum is exactly what the limiter charges.
The gateway's own behavior then confirms it: the first `429` must land where the sum says
the budget runs out, and the check fails if it does not.

Counters live for the 600-second window, so the run is sequenced to keep each agent and
model in a known state (a fresh model name per scenario where needed). The script fails
if the walkthrough ever takes close to the window, since a counter could reset
mid-run and turn an expected `429` into a `200`.

## The policy

Everything the demo enforces lives in `token-policy.yaml`, loaded by the `policy` filter.

- **`identity/jwt` (`jwt-agent`)** verifies the agent's RS256 token and maps its `sub`
  claim to `subject.id`.
- **`ratelimit/limitador` (`token-limit`)** runs at both LLM hooks:

  ```yaml
  - name: token-limit
    kind: ratelimit/limitador
    hooks: [ratelimit.llm_input, ratelimit.llm_output]
    capabilities: [read_subject]
    config:
      namespace: llm-tokens
      unit: tokens
      missing_usage_charge: 40          # charged when a response reports none (or zero)
      bindings:
        subject_id: subject.id
        model: llm.model.id
      limits:
        - max: 90                       # per agent, per model
          seconds: 600
          variables: [subject_id, model]
        - max: 150                      # shared by all agents, `small` only
          seconds: 600
          conditions: ["model == 'small'"]
  ```

  `ratelimit.llm_input` denies once a counter has reached its `max`;
  `ratelimit.llm_output` charges the tokens the response reported to **every matching
  counter**, so one call advances both the per-agent and the shared counter. A request is
  admitted only if every matching counter has room.

Routing decides where the limiter applies: `routes: [{ llm: "*", rate_limits: [token-limit] }]`.
Authentication is global.

## Verification

`run-demo.sh` is the repeatable check and the deterministic path: the model reports
programmed usage and the "agent" is the script. For every step it asserts the HTTP status
at the gateway, the response headers where they matter, and the model's served count per
model, so a denial is proven to stop dispatch and not only to return a message. Any
unexpected status, header, or count makes it exit nonzero, including the over-budget
`429`, the fallback charge, and the identity denials.

## Watch it run

An optional **recording harness** (`record/`) plays all eight steps in a three-pane
terminal: a policy **spotlight** (the lines in play, highlighted), the **gateway
activity** (each request admitted `↗` or denied `✗`, from the `access_log` file sink),
and the **agent REPL**, which shows each call's `Spent so far`. It targets about four
minutes and prints the planned and measured length; that target is best-effort, not a
limit. The committed proof of the policy outcomes remains `run-demo.sh`.

```bash
python3 -m venv record/.venv
record/.venv/bin/pip install -r record/requirements.txt asciinema

# Watch it live (detach with Ctrl-b d; the harness tears everything down on exit).
record/.venv/bin/python record/record_demo.py

# Capture it to record/demo.cast, then render a GIF.
record/.venv/bin/python record/record_demo.py --record
agg record/demo.cast record/demo.gif

# Headless check that the panes render (for CI).
record/.venv/bin/python record/record_demo.py --selftest
```

To drive the agent by hand, type ticket text for a call, `/as <agent-blue|agent-green|nosub|none>`
to switch identity, and `/model <name>` to change the model. The agent never chooses the
token count; the harness programs each call's reported usage.

## Scope

**PPE enforces:** the token budget check before the model call, the charge from the
usage the model reported, keying on the verified `subject.id` and the model, a limit
shared across agents, the fallback charge, and the `429` with its rate-limit headers.

**The host and fixtures supply:** dispatching `ratelimit.llm_output` after the response
(core, praxis#1852), rendering the headers on the `429` (core, praxis#1795), buffering
the response body (`body_access: read_write`), the static JWKS issuer standing in for an
IdP, and the mock model standing in for a real inference service.

**Out of scope:** reservation-based admission that bounds overshoot
([policy#404](https://github.com/praxis-proxy/policy/issues/404)); durable or shared
counter storage; exposing the limiter's counter; metering, billing, and dollar budgets.
For the request-count variant see [`ratelimit-agents-requests`](../ratelimit-agents-requests/).
The separate asynchronous `experimental-quota` plugin is a different design.

## Known limitations

- **Best-effort budget.** `max` is not a hard ceiling. The check reads committed tokens,
  not tokens in flight, so one large completion, or concurrent requests, can carry a
  counter past `max` (step 7).
- **Not settled today:** event-stream (SSE) responses
  ([praxis#1854](https://github.com/praxis-proxy/praxis/issues/1854)), and requests that
  end before the response body does, such as a client disconnect, an upstream reset, or
  a response over the buffer cap
  ([praxis#1856](https://github.com/praxis-proxy/praxis/issues/1856)). A client can
  currently avoid a charge in those cases. Cached-input and reasoning token fields are
  not filled from response bodies
  ([praxis#1855](https://github.com/praxis-proxy/praxis/issues/1855)). The demo uses
  non-streaming responses and does not show these as working.
- **`body_access: read_write` required.** A token limiter refuses to load under
  `read_only` ([praxis#1853](https://github.com/praxis-proxy/praxis/issues/1853)), and
  the first response byte waits for the whole body, up to the buffer cap.
- **LLM routes only.** The token limiter is valid on `llm:` routes, `global`, and
  `global.defaults.llm`, and is rejected on `tool:`, `http:`, `resource:`, and `prompt:`
  routes.
- **In-memory counters.** They are per instance, reset on restart or config reload, and
  are not shared across replicas.

## Files

| File | Purpose |
| --- | --- |
| `run-demo.sh` | One-command build, launch, and verification (exits nonzero on any unexpected outcome). |
| `build-praxis.sh` | Clones and builds core `praxis` at the pinned commit with `--locked`, `panic=unwind`, and the `policy-experimental-ratelimit` feature. |
| `praxis.yaml` | Gateway config: listener, `policy → router → load_balancer`, `body_access: read_write`. |
| `token-policy.yaml` | The policy document: `identity/jwt` + `ratelimit/limitador` in token mode, with the per-agent and shared limits. |
| `docker-compose.yml` | The two sidecars (jwt-issuer, mock model) with health checks. |
| `mock-model.py` | Deterministic mock LLM: reports programmed usage, can fail on request, counts what it served per model via `/__count`. |
| `jwt-issuer.py` | Static JWKS server (serves only `jwks.json`). |
| `jwt/generate.sh` | Mints the RSA key, JWKS, and the `agent-blue` / `agent-green` / `nosub` tokens. |
| `record/` | Optional recording harness (policy spotlight · gateway activity · agent REPL). See **Watch it run**. |
