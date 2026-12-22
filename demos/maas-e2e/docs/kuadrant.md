# The Kuadrant head-to-head, described — this demo does not deploy Kuadrant nor apply anything on this page

The RHOAI/MaaS use cases this demo serves were derived from the reference
MaaS [AuthPolicy](https://github.com/opendatahub-io/models-as-a-service) and
validated against it in a Kuadrant environment while the demo was being
built. The live comparison is deliberately NOT part of this demo: nothing
here installs Kuadrant, and none of the manifests below are applied. This
page records what the comparison looked like, so a reader who wants to
replay it can.

**To run the comparison yourself**, install Kuadrant on any Kubernetes
cluster following the official docs:
<https://kuadrant.io/docs/kuadrant-operator/latest/installation/> (the demo
environment that produced these numbers used Kuadrant 1.6.1, the Istio
Gateway API flavour, on Kind). Then adapt the reference AuthPolicy below to
your cluster and point it at the same httpbin echo + the same mock MaaS API
(`mock-maas.maas.svc.cluster.local:8080`) the demo deploys; the
`maas.test.nip.io` host and the `providers` namespace are the conventions
the recorded commands used.

## The reference AuthPolicy

Reference — this demo does not deploy Kuadrant nor apply it. The manifest
below is the adapted form the comparison ran: the base policy from the MaaS
repository with the external-OIDC merge patch folded in, two adaptations
only (the namespace, and the placeholder metadata URL → the mock's
in-cluster URL). Everything else is verbatim, including the TokenReview
audiences — the same list the PPE config uses, so both sides run the
identical check.

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: kuadrant-ingressgateway
  namespace: gateway-system
spec:
  gatewayClassName: istio
  listeners:
    - name: http
      protocol: HTTP
      # the reference assumes an existing platform gateway; the recorded run
      # accepted any *.nip.io host on the installed istio class
      hostname: "*.nip.io"
      port: 80
      allowedRoutes:
        namespaces:
          from: All
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: maas-api-route
  namespace: providers
spec:
  parentRefs:
    - name: kuadrant-ingressgateway
      namespace: gateway-system
  hostnames: ["maas.test.nip.io"]
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /maas-api
      filters:
        - type: URLRewrite
          urlRewrite:
            path:
              type: ReplacePrefixMatch
              replacePrefixMatch: /anything/maas-api
      backendRefs:
        # the reference assumes the MaaS upstream; the comparison echoes
        # through the same httpbin the Praxis gateway fronts
        - name: httpbin
          port: 8000
---
apiVersion: kuadrant.io/v1
kind: AuthPolicy
metadata:
  name: maas-api-auth-policy
  # the reference has no namespace; the policy sits beside its targetRef
  namespace: providers
spec:
  targetRef:
    group: gateway.networking.k8s.io
    kind: HTTPRoute
    name: maas-api-route
  # Skip auth for the health endpoint so unauthenticated readiness probes
  # get a 200. Auth is evaluated before URLRewrite, so the path is still
  # /maas-api/health.
  when:
    - predicate: 'request.path != "/maas-api/health" || request.method != "GET"'
  rules:
    authentication:
      # API key authentication (for sk-oai-* tokens) — priority 0.
      api-keys:
        when:
          - selector: request.headers.authorization
            operator: matches
            value: "^Bearer sk-oai-.*"
        plain:
          selector: request.headers.authorization
        priority: 0
      # oidc-identities — validate JWTs against the external IdP FIRST
      # (priority 1, before TokenReview, per the patch's own ordering
      # warning below). Keycloak access tokens succeed here; cluster tokens
      # fail verification — Authorino 0.28.1 with `issuerUrl` fetches the
      # IdP's keys and checks signatures, and does not check the JWT `iss`
      # claim by default, so a cluster token fails because its signing key
      # differs, not an issuer check — and falls through to
      # openshift-identities, the fall-through PPE cannot express.
      oidc-identities:
        when:
          - predicate: '!request.headers.authorization.startsWith("Bearer sk-oai-") && request.headers.authorization.matches("^Bearer [^.]+\\.[^.]+\\.[^.]+$")'
        jwt:
          # the pinned in-cluster issuer of the demo's Keycloak realm
          issuerUrl: http://keycloak.keycloak.svc.cluster.local:8080/realms/maas
        priority: 1
      # OpenShift token authentication (fallback for non-API-key tokens),
      # priority 2 — AFTER the JWT method so Keycloak tokens never hit
      # TokenReview first. The audiences stay verbatim: already the
      # kind-compatible values, and the same list the PPE config carries.
      openshift-identities:
        when:
          - predicate: '!request.headers.authorization.startsWith("Bearer sk-oai-")'
        kubernetesTokenReview:
          audiences:
            - https://kubernetes.default.svc
            - maas-default-gateway-sa
        priority: 2
    metadata:
      # Validate API key via HTTP callback (only runs for API key auth).
      apiKeyValidation:
        when:
          - selector: request.headers.authorization
            operator: matches
            value: "^Bearer sk-oai-.*"
        http:
          # the reference's placeholder URL, adapted to the mock MaaS API
          url: http://mock-maas.maas.svc.cluster.local:8080/internal/v1/api-keys/validate
          method: POST
          contentType: application/json
          body:
            expression: '{"key": request.headers.authorization.replace("Bearer ", "")}'
        priority: 0
    authorization:
      # API keys are inference credentials and must not be used to mint more
      # API keys. AuthPolicy evaluates the external path before the
      # HTTPRoute URLRewrite.
      deny-api-key-management:
        when:
          - predicate: 'request.headers.authorization.startsWith("Bearer sk-oai-") && (request.path == "/maas-api/v1/api-keys" || request.path.startsWith("/maas-api/v1/api-keys/"))'
        patternMatching:
          patterns:
            - predicate: "false"
        priority: 0
      # Reject client-supplied identity headers; Authorino injects these
      # after auth.
      deny-client-identity-headers:
        metrics: false
        priority: 0
        patternMatching:
          patterns:
            - predicate: '!("x-maas-username" in request.headers)'
            - predicate: '!("x-maas-group" in request.headers)'
      # Check API key is valid (only for API key auth)
      api-key-valid:
        when:
          - selector: request.headers.authorization
            operator: matches
            value: "^Bearer sk-oai-.*"
        patternMatching:
          patterns:
            - selector: auth.metadata.apiKeyValidation.valid
              operator: eq
              value: "true"
        priority: 0
      # oidc-client-bound — the azp-bound rule, guarded to JWT identities
      # ("OpenShift TokenReview identities do not have azp; without this
      # guard the rule still matched JWT-shaped Bearer tokens and denied
      # with 403" — the patch's own comment).
      oidc-client-bound:
        when:
          - predicate: '!request.headers.authorization.startsWith("Bearer sk-oai-") && request.headers.authorization.matches("^Bearer [^.]+\\.[^.]+\\.[^.]+$") && has(auth.identity.azp)'
        patternMatching:
          patterns:
            - selector: auth.identity.azp
              operator: eq
              value: maas-client
        priority: 1
    response:
      success:
        headers:
          # Three-way CEL expressions handle API keys, OIDC JWT, and
          # OpenShift TokenReview without any 'when' clause. Username: from
          # API key validation; else the JWT's preferred_username; else its
          # sub; else the TokenReview username.
          X-MaaS-Username:
            plain:
              expression: >-
                (has(auth.metadata) && has(auth.metadata.apiKeyValidation)) ?
                auth.metadata.apiKeyValidation.username :
                (has(auth.identity.preferred_username) ?
                auth.identity.preferred_username :
                (has(auth.identity.sub) ? auth.identity.sub : auth.identity.user.username))
          # Groups: from API key validation as a JSON array; else the JWT's
          # groups claim with system:authenticated prepended; else the
          # TokenReview user's groups, likewise prepended.
          X-MaaS-Group:
            plain:
              expression: >-
                (has(auth.metadata) && has(auth.metadata.apiKeyValidation)) ?
                (size(auth.metadata.apiKeyValidation.groups) > 0 ?
                '["' + auth.metadata.apiKeyValidation.groups.join('","') + '"]' :
                '["system:authenticated"]') :
                (has(auth.identity.groups) && size(auth.identity.groups) > 0 ?
                '["system:authenticated","' + auth.identity.groups.join('","') + '"]' :
                (has(auth.identity.user) && has(auth.identity.user.groups) && size(auth.identity.user.groups) > 0 ?
                '["system:authenticated","' + auth.identity.user.groups.join('","') + '"]' :
                '["system:authenticated"]'))
          # Subscription: from API key validation (kept from the base
          # policy verbatim — the patch keeps it too).
          X-MaaS-Subscription:
            when:
              - selector: request.headers.authorization
                operator: matches
                value: "^Bearer sk-oai-.*"
              - selector: auth.metadata.apiKeyValidation.subscription
                operator: neq
                value: ""
            plain:
              selector: auth.metadata.apiKeyValidation.subscription
            priority: 0
```

## The reference TokenRateLimitPolicy

Reference — this demo does not deploy Kuadrant nor apply it. Reproduced
verbatim from the example posted on praxis-proxy/policy#308 by the Kuadrant
author, with `SUBID1/2/3` as the demo's tier ids:

```yaml
apiVersion: kuadrant.io/v1alpha1
kind: TokenRateLimitPolicy
metadata:
  name: maas-trlp-llama-3
  namespace: istio-system          # same as the HTTPRoute
spec:
  targetRef:
    group: gateway.networking.k8s.io
    kind: HTTPRoute
    name: llama-3
  limits:
    # gold-sub: 10000/1m + 500000/1d
    # limit name = "tokens-" + rates joined with "-"
    # e.g. "tokens-10000-per-1m-500000-per-1d"
    tokens-10000-per-1m-500000-per-1d:
      rates:
        - limit: 10000
          window: 1m
        - limit: 500000
          window: 1d
      when:
        - predicate: >-
            auth.identity.selected_subscription_id == "SUBID1"
            && !request.path.endsWith("/v1/models")
      counters:
        - expression: auth.identity.selected_subscription_id
        - expression: auth.identity.userid

    # silver-sub: 1000/1m
    tokens-1000-per-1m:
      rates:
        - limit: 1000
          window: 1m
      when:
        - predicate: >-
            auth.identity.selected_subscription_id == "SUBID2"
            && !request.path.endsWith("/v1/models")
      counters:
        - expression: auth.identity.selected_subscription_id
        - expression: auth.identity.userid

    # free-sub: unlimited (no rates, no counters)
    tokens-unlimited:
      when:
        - predicate: >-
            (auth.identity.selected_subscription_id == "SUBID3")
            && !request.path.endsWith("/v1/models")
```

## The construct-by-construct mapping onto the PPE config

The PPE side is the `maas-token-rl` plugin in
[config/ppe.yaml](../config/ppe.yaml) (`ratelimit/limitador`,
`hooks: [ratelimit.llm_input, ratelimit.llm_output]`, `unit: tokens` —
admission at `llm_input`, settlement at `llm_output`).

| TRLP construct | PPE equivalent | Runs in this demo? |
| :--- | :--- | :--- |
| `spec.targetRef` — policy attached to `HTTPRoute llama-3` | No targetRef: the policy document is bound to the gateway (`config_path`), and scope comes from route placement — every `llm:` route lists `maas-token-rl` with a `config:` override changing only `namespace` (`maas-tokens-llama`/`-mockmodel`/`-qwen`), so each model route gets its own counter set ("within the model's scope") | **Yes** |
| `tokens-10000-per-1m-500000-per-1d` — gold, two rates applying together | Two limit rows in the policy document itself — `{ max: 10000, seconds: 60 }` and `{ max: 500000, seconds: 86400 }`, both conditioned `subscription == 'SUBID1'`; Limitador enforces **every matching limit**, so exhausting either window denies. The reference numbers live in the document (the CR→limits materialization step collapsed into it) | **Yes** — and the denial is a real **429 with `Retry-After` + `X-RateLimit-Limit/Remaining/Reset`**, the TRLP's own wire shape |
| `tokens-1000-per-1m` — silver | `{ max: 1000, seconds: 60 }` conditioned `subscription == 'SUBID2'` | **Yes** |
| `tokens-unlimited` — free tier, `when` names SUBID3, no rates/counters | No limit row for `SUBID3`: unlimited-by-omission. Deliberate: it is the reference TRLP's own shape (its `when` predicates name the tiers; nothing catches an unknown id). Production hardening: explicit free + catch-all rows, and a reviewed CR→document materialization step | **Yes** (documented-as-intended) |
| `when: selected_subscription_id == "SUBIDn"` | The subscription id comes from the **validated directory record** (`claim.subscription` — kept from the mock's validate response, not client-supplied), bound via `bindings: { subscription: claim.subscription }` and materialized as the limit rows' `conditions:` | **Yes** |
| `&& !request.path.endsWith("/v1/models")` — the `/v1/models` exclusion | Automatic: limiters are listed only on `llm:` routes; the `http: { path: /v1/models }` route never runs one | **Yes** |
| `counters: [selected_subscription_id, userid]` — the **compound** token-counter key | **Maps verbatim** — `bindings: { subscription: claim.subscription, user: subject.id }` + `variables: [subscription, user]`: every (subscription, user) pair gets its own counter per window | **Yes** |
| Check semantics — budget is a ceiling, not a reservation | Best-effort, documented: `ratelimit.llm_input` probes delta-1 against **committed** tokens; a burst can overshoot by (in-flight) × (cap + prompt), and a single large completion can pass the window past `max` (the guide's worked example: 99,999 committed + 8,000 → 107,999). Settlement (`llm_output`) charges `total_tokens`; missing/invalid usage charges `missing_usage_charge: 8192`; a response-policy denial after generation still settles; upstream failure before generation does not; a second `llm_output` charges nothing | **Yes** (documented) |
| SSE streams | **Never settle** — the settle skips event streams (uncharged); streams are bounded in practice by the request-count limiter and the enforced `max_tokens` cap. Upstream-worthy | **Yes** (the gap, asserted by scenario 07) |
| Counter persistence (Kuadrant: Limitador-backed, survives gateway restarts) | In-process: counters **reset on restart/reload** (scenario 07 asserts the reset — the honest semantics). The Redis-backed shared counters (`storage: redis` + `experimental-ratelimit-redis`; token and request counters stay apart even in one namespace) are the adopter path for cross-replica persistence | **Differs** (documented honestly) |
| TRLP deployed as a Kuadrant CR beside the AuthPolicy | Not deployed: the comparison ran only the adapted AuthPolicy above; a live TRLP was the stretch goal and was not attempted | **No** (optional) |

## The live divergences a replayer would see

Same verdict classes on nearly every case. The named divergences, each with
its root cause:

- **The Bearer-Keycloak composition row — the gap.** A Keycloak JWT sent the
  real-world way (`Authorization: Bearer eyJ…`, no custom header) on a route
  that also accepts cluster tokens: **Kuadrant 200** (Authorino tries
  `oidc-identities` at priority 1 and the Keycloak token validates there —
  the fall-through is the path cluster tokens take: Authorino 0.28.1 with
  `issuerUrl` does not check the JWT `iss` claim by default, so a cluster
  token fails verification because its signing key differs, and reaches
  `openshift-identities` at priority 2) vs **PPE 401**
  `auth.token_unauthenticated` (the selected branch's
  verdict is final; no condition can split the same-shape `Bearer eyJ…`
  populations). This is the composition gap scenario 09 probes on the PPE
  side and the X-Oidc-Token convention works around; the recorded upstream
  fix is an issuer-aware condition attribute —
  [praxis-proxy/policy#484](https://github.com/praxis-proxy/policy/issues/484),
  open at the time of writing.
- **The wrong-audience row.** A token of a client with no audience mapper:
  **Kuadrant 403** (Authorino does not check `aud` at authentication — the
  token passes auth and dies at the `oidc-client-bound` azp rule) vs
  **PPE 401** `auth.audience_mismatch` (the JWT resolver requires `aud` at
  authentication). Same verdict class (deny), different layer.
- **The path-canonicalization row — PPE is the stricter side.** Non-canonical
  management-path spellings (`//`, `;x`, `?x`): the reference's
  `deny-api-key-management` rule is bypassed live on Envoy's normalized
  `request.path` (200, reaches the echo), while the PPE config denies all
  ten spellings at both layers (403, never the echo). The PPE policy
  compensates in config for a host that never canonicalizes the raw path —
  which matters because a `%61pi-keys` spelling reaches a Go mint handler.
- Two smaller, recorded status-class notes: an invalid API key is Authorino
  **403** (its `api-key-valid` rule is an authorization rule) vs PPE **401**
  (the resolver denies); and `x-api-key`-only requests are PPE **200** (the
  group's header branch) where the reference policy above answers **401**
  (its base form has no `x-api-key` rule — the PPE config implements the
  gateway variant's addition).

