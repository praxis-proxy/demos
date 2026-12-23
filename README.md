# Praxis demos
[![FOSSA Status](https://app.fossa.com/api/projects/git%2Bgithub.com%2Fpraxis-proxy%2Fdemos.svg?type=shield)](https://app.fossa.com/projects/git%2Bgithub.com%2Fpraxis-proxy%2Fdemos?ref=badge_shield)


Runnable, self-contained demos and setups for [Praxis](https://github.com/praxis-proxy/praxis).
Each demo lives under `demos/<name>/` with its own README.

See also [experimental builds](https://github.com/praxis-proxy/experimental).

## Demos

| Demo | Description |
|------|-------------|
| [anthropic-messages](demos/anthropic-messages/) | Route Anthropic `/v1/messages` requests to any backend — Anthropic API, vLLM, or OpenAI-compatible — with optional format transformation via composable filters. |
| [authpolicy-transpiler](demos/authpolicy-transpiler/) | Offline CLI that transpiles a Kuadrant `AuthPolicy` into Praxis policy config (a `policy`-filter block plus a Praxis Policy Engine policy document), with a coverage report showing what maps to CEL and what is out of scope. |
| [policy-engine](demos/policy-engine/) | Identity-aware policy enforcement on all three MCP primitives (tools, prompts and resources) with Cedar, CEL, or OPA/Rego: user and workload authentication, scoped token delegation, trusted identity headers, human approval, data redaction, PII blocking, and cross-primitive session taint controls. An optional SPIRE layer demonstrates node and workload attestation. |
| [policy-engine-audit](demos/policy-engine-audit/) | Audit trail for the policy engine: every allow, deny or redact leaves the gateway as a signed, hash-chained OCSF record through the `ocsf-audit` sink, and an independent append-only ledger receipts each one. Live HR-copilot chat with a prompt-injection beat, plus tamper and restart proofs. |
| [policy-metadata](demos/policy-metadata/) | External metadata in policy decisions: the policy engine fetches an account's live standing over HTTP with the builtin `metadata/http` source and decides on it with predicates and CEL. Covers caching, a mid-session suspension, and fail-closed behavior when the source is slow, down, or refused. |
| [policy-credential-injection](demos/policy-credential-injection/) | Routed provider credentials: the router picks the provider, a metering service fetched with `metadata/http` says which keys the caller is entitled to, and the policy engine binds the one key left. Same model, two callers, two OpenAI keys. Covers fail-closed refusals, live entitlement changes, key rotation without a restart and the bind audit trail. |
| [maas-e2e](demos/maas-e2e/) | The RHOAI/MaaS 3.7 gateway on a Kind cluster: a praxis-ai gateway with the PPE in front of mock and real inference providers — API-key/Keycloak-JWT/TokenReview precedence without fallback, token budgets from MaaS Subscriptions, and entitlement-selected provider credentials bound on real inference — with a smoke check, an acceptance suite and nine runnable scenarios. |
| [ppe-vault-delegation](demos/ppe-vault-delegation/) | Per-user GitHub credential delegation through Praxis AI and PPE using a self-hosted Vault Community dev server. |
| [openai-responses-stateless](demos/openai-responses-stateless/) | Stateless passthrough for OpenAI `/v1/responses` with `store: false`. Praxis classifies the request, detects stateless mode, and proxies directly to vLLM — no buffering, no persistence, no transformation. |
| [openai-responses-codex-passthrough](demos/openai-responses-codex-passthrough/) | Live Codex CLI passthrough to the OpenAI Responses API. Demonstrates model alias rewriting, default injection, effective-model headers, SSE, and a Codex-owned tool loop. Run the [all-in-one narrated demo](demos/openai-responses-codex-passthrough/README.md#all-in-one-recommended) or each [step individually](demos/openai-responses-codex-passthrough/README.md#step-by-step-multi-terminal). |
| [openai-responses-multi-turn](demos/openai-responses-multi-turn/) | Multi-turn conversation (non-streaming) for the OpenAI Responses API. Praxis stores turn 1 in SQLite, then rehydrates the conversation history on turn 2 via `previous_response_id` and rebuilds the request body before forwarding to vLLM. |
| [openai-responses-streaming-multi-turn](demos/openai-responses-streaming-multi-turn/) | Streaming multi-turn with `previous_response_id`. Turn 1 non-streaming stored in SQLite, turn 2 streaming with rehydrated history — SSE events accumulated by `openai_stream_events` and persisted at end-of-stream. |
| [openai-responses-compact](demos/openai-responses-compact/) | History compaction for the OpenAI Responses API. Turn 1 is stored in SQLite; on the follow-up Praxis rehydrates the history and, once it crosses `compact_threshold`, summarizes prior turns via an inference callout before forwarding. Also shows the explicit `POST /v1/responses/compact` endpoint returning a `response.compaction` object. |
| [openai-conversations](demos/openai-conversations/) | Full CRUD lifecycle for the OpenAI `/v1/conversations` API handled entirely locally by Praxis — create, retrieve, update, delete conversations and items, all backed by SQLite with no upstream traffic. |
| [openai-conversations-multi-turn](demos/openai-conversations-multi-turn/) | Multi-turn via `conversation` field — create a conversation, reference it by ID on each turn. Praxis rehydrates stored items, forwards full context to vLLM, and auto-appends input+output back to the conversation. |
| [openai-responses-file-resolve](demos/openai-responses-file-resolve/) | File resolution + document extraction — send a `file_id` in a Responses API request, Praxis resolves it via OGX, extracts text content, and converts `input_file` → `input_text` for vLLM. |
| [openai-responses-agentic-loop](demos/openai-responses-agentic-loop/) | Server-side agentic loop — model calls an MCP tool, Praxis dispatches to the MCP server and loops the result back to the model for a final answer. No client-side orchestration needed. |
| [openai-responses-file-search](demos/openai-responses-file-search/) | Server-side file search — model calls file_search, Praxis dispatches to OGX's vector store search API, loops back with ranked results, and the model answers grounded in retrieved documents. |
| [openai-responses-streaming-agentic-loop](demos/openai-responses-streaming-agentic-loop/) | Streaming agentic loop — one logical SSE stream preserved across multiple IRR rounds. Model calls a tool mid-stream (web search or MCP), Praxis withholds the terminal event, dispatches, and streams the final answer — `response.created` and `response.completed` each appear exactly once. |
| [skillberry-agent-proxy](demos/skillberry-agent-proxy/) | A fully automated demo of Praxis as an agentic gateway for the Skillberry Agent platform, based on [skillberry-agent-praxis-poc](https://github.com/skillberry-ai/skillberry-agent-praxis-poc) |
| [ratelimit-agents-requests](demos/ratelimit-agents-requests/) | Per-agent request rate limiting with the experimental PPE `ratelimit/limitador` plugin (embedded Limitador): an agent's calls to a shared model are counted per verified `subject.id`, and over-budget calls get a real `429` at the gateway before the model runs, with per-route budgets and unmetered routes. Deterministic verification plus a recorded three-pane walkthrough. |
| [policy-ratelimit-tokens](demos/policy-ratelimit-tokens/) | Per-agent, per-model **token** rate limiting with the experimental PPE `ratelimit/limitador` plugin (`unit: tokens`, embedded Limitador): the budget is checked before the model call and charged with the usage the model reports, plus a model-wide shared limit, a fallback charge when usage is missing, and the draft-03 `X-RateLimit-*` headers on a `429`. Deterministic verification plus a recorded three-pane walkthrough. |

## Grid QuickStarts

Multi-cluster Grid demos that prove distributed inference routing with
runtime assertions. Each demo requires a local
[praxis-proxy/grid](https://github.com/praxis-proxy/grid) checkout
(or set `GRID_REPO`), Docker, kind, and Rust.

| Demo | Description |
|------|-------------|
| [grid-glb-demo](demos/grid-glb-demo/) | Local GTM emulator, multiple active edges, independent provider selection |
| [grid-workload-inference](demos/grid-workload-inference/) | Cluster-local workload entry without public ingress |
| [grid-llmd-pool-metrics](demos/grid-llmd-pool-metrics/) | EPP telemetry, Grid scoring, A-to-B-to-A capacity failover |
| [grid-combined-site](demos/grid-combined-site/) | Consumer and secured provider roles colocated at each site |
| [grid-llmd-litellm](demos/grid-llmd-litellm/) | Enrolled two-site grid over llm-d, routed by grid_site_route, behind a litellm front door that owns caller auth |
| [grid-llmd-litellm-mtls](demos/grid-llmd-litellm-mtls/) | A litellm front door over mTLS to one hub, which routes to two llm-d sites; a separate front door CA keeps callers out of the Grid CA |

## Grid Labs and Guides

Script-driven Grid demos and reference guides for specific topics.

| Demo | Description |
|------|-------------|
| [grid-route53-edge-entry](demos/grid-route53-edge-entry/) | Route 53 DNS edge selection with Grid provider routing on existing OpenShift clusters |
| [grid-metrics-mtls](demos/grid-metrics-mtls/) | Secret-backed TLS and mTLS for InferenceProvider metrics scraping |

## MaaS Labs

| Demo | Description |
|------|-------------|
| [maas-ipp](demos/maas-ipp/) | Single-cluster MaaS IPP lab reproducing the stock MaaS Kind datapath with Forge |

## Layout

```text
demos/
  <name>/
    README.md        # what it shows and how to run it
    ...              # configs, scripts, and any services
```

## Media and Large Files

Do not commit videos or other large binary media to this repository. They bloat
the git history for everyone who clones or fetches, and git cannot compress
already-compressed formats like MP4.

Instead, upload media as GitHub artifacts (e.g. drag files into markdown editor
on the web, or use a release asset, or a workflow artifact) and link them from
the relevant documentation.

## License

Apache-2.0


[![FOSSA Status](https://app.fossa.com/api/projects/git%2Bgithub.com%2Fpraxis-proxy%2Fdemos.svg?type=large)](https://app.fossa.com/projects/git%2Bgithub.com%2Fpraxis-proxy%2Fdemos?ref=badge_large)