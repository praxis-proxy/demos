# Prompts and resources: a guided walkthrough (scenarios 15–28)

Scenarios 01–12 cover MCP **tools**, 13–14 cover SPIRE and Verify overlays.
This guide covers the other two MCP primitives: **prompts** (`prompts/get`) and
**resources** (`resources/read`). It assumes you already know PPE routes, APL
rules, and taint labels. It is a reading order and a way to check each result,
not an introduction.

The README has the reference table (see "Prompt and resource scenarios") and the
background section ("Prompts and resources"). This guide walks the scenarios in
a learning order and shows the log line that proves each one.

## What is being tested

| Capability | Where it shows up | Scenarios |
|---|---|---|
| Identity gate on a prompt or resource route (`require(role.hr)`) | `cmf.prompt_pre_invoke`, `cmf.resource_pre_fetch` | 15, 16, 17, 28 |
| Response redaction decided per caller (`result:` + `redact(!perm.view_ssn)`) | prompt and resource responses | 18, 19 |
| Request redaction before the server sees it (`args:`) | prompt arguments | 21 |
| Taint set before the call (`taint(secret, session)`) blocks a later tool | cross-primitive data flow | 20 |
| Taint set after the call blocks a later tool (end-to-end) | cross-primitive data flow | 26 |
| Taint set after the call from the response (`post_invocation` with `result != ''`) | resource, prompt and tool responses | 22, 23, 24 |
| Field rule on the request (`args.uri == ...: deny(...)`, `args.employee_id == ...: deny(...)`) | resource and prompt requests | 25, 27 |

The same pipeline (`require`, `taint`, `redact`, `deny`, `run`) works on all
three primitives. Only the route key and the hook name differ:

| MCP method | Route key | Pre hook | Post hook |
|---|---|---|---|
| `tools/call` | `tool:` | `cmf.tool_pre_invoke` | `cmf.tool_post_invoke` |
| `prompts/get` | `prompt:` | `cmf.prompt_pre_invoke` | `cmf.prompt_post_invoke` |
| `resources/read` | `resource:` | `cmf.resource_pre_fetch` | `cmf.resource_post_fetch` |

## Before you start

The default gateway uses Policy 0.4.1. Scenarios 18, 19, 22, 23, 25, 26 and 27
require a newer gateway with both dependencies listed under [Limits](#limits).
Changing the plugin checkout alone produces incompatible Policy crates.

1. Work from the demo folder:
   ```bash
   cd demos/demos/policy-engine
   ```
2. Build and start (resets the containers):
   ```bash
   GATEWAY_PROFILE=debug ./build-gateway.sh
   GATEWAY_BIN="$PWD/gateway/target/debug/policy-engine-gateway" ./restart.sh
   ```
3. Pick a policy file with `GATEWAY_CONFIG`. All three carry the same prompt and
   resource routes and pass the same scenarios:

   | Policy engine | `GATEWAY_CONFIG` | Policy file |
   |---|---|---|
   | Cedar | `praxis.yaml` | `policy-cedar.yaml` |
   | CEL | `praxis-cel.yaml` | `policy-cel.yaml` |
   | OPA (default in `restart.sh`) | `praxis-opa.yaml` | `policy-opa.yaml` |

   Example: `GATEWAY_CONFIG=praxis-cel.yaml GATEWAY_BIN=... ./restart.sh`.
4. Watch the gateway in a second terminal: `tail -F gateway.log`. A policy deny
   writes `request body rejected by filter filter="policy" status=200`.
   See what the HR server received with `docker compose logs --tail 30 hr-mcp`.

Personas used below: **Bob** (HR, has `view_ssn`), **Eve** (HR, no `view_ssn`),
**Alice** (engineer, not HR).

Run any scenario with `./scenarios/<name>.sh`.

---

## Part 1. Allow and deny (15, 16, 17)

**Capability:** `require(role.hr)` gates prompt and resource access the same way
it gates tools. A deny comes back as the standard JSON-RPC error (`-32001`).

### 15 · Prompt allow (`15-prompt-allow.sh`)
- **Who:** Bob asks for the `summarize-report` prompt.
- **Rule:** the prompt route's `require(role.hr)`.
- **Expect:** `200 OK` with the prompt text (the SSN is visible, because Bob has `view_ssn`).
- **Proof:** the scenario output has the real prompt text, and `hr-mcp` shows
  `prompt = summarize-report`.

### 16 · Prompt deny (`16-prompt-deny.sh`)
- **Who:** Alice asks for the same prompt.
- **Expect:** an error envelope with
  `X-Policy-Violation: routes.prompt:summarize-report.pre_invocation[0]`.
- **Proof:** one new `rejected by filter` line in `gateway.log`, and **no**
  request in `hr-mcp`. The gateway stopped the call before the server.

### 17 · Resource allow (`17-resource-allow.sh`)
- **Who:** Bob reads `hr://employees/compensation`.
- **Rule:** `require(role.hr)`, then `taint(secret, session)`, then `run(audit-log)`.
- **Expect:** `200 OK` with employee data including SSNs. The session now carries `secret`
  (used in scenario 20).
- **Proof:** the SSN `123-45-6789` is in the output, and there is no deny in `gateway.log`.

## Part 2. Redaction (18, 19, 21)

**Capability:** the policy decides what a caller may see (`result:`) and what
the server may receive (`args:`).

The response rule on both routes is:
```yaml
result:
  content: "str | redact(!perm.view_ssn)"
```
It replaces the **whole** `result.content` with `[REDACTED]`, not only the SSN.
Resource and prompt content are plain strings, and APL has no substring masking
yet.

### 18 · Resource redaction (`18-resource-redact.sh`)
- **Who:** Eve reads `hr://employees/compensation`.
- **Expect:** `"text": "[REDACTED]"`, and no SSN in the response.
- **Proof:** `hr-mcp` still logged the real SSN, so the gateway redacted it on the
  way back, not the server.

### 19 · Prompt redaction per caller (`19-prompt-redact.sh`)
- **Who:** Eve (S1), then Bob as a control (S2), same request.
- **Expect:** Eve gets `[REDACTED]`. Bob sees the SSN.
- **Why two steps:** S2 proves the policy chose by `perm.view_ssn`; the gateway
  does not redact every prompt.

### 21 · Prompt argument redaction (`21-prompt-arg-redact.sh`)
- **Who:** Eve sends an SSN in the prompt arguments.
- **Rule:** the prompt route's `args: ssn: "str | redact(!perm.view_ssn)"`.
- **Expect:** `Upstream saw args.ssn = '[REDACTED]'`.
- **Proof:** `hr-mcp` logs `"ssn": "[REDACTED]"` and never `999-88-7777`.
  This is the request side. Scenario 19 is the response side.

## Part 3. Session taint (20, 22, 23, 24, 26)

**Capability:** data a session has touched blocks later actions in the same
session, across primitives. The `send_email` route denies on these labels:

```yaml
- "security.labels contains \"secret\": deny('external email blocked: this session accessed secret data', 'session_tainted_secret')"
- "security.labels contains \"pii_tool\": deny(..., 'session_tainted_pii_tool')"
- "security.labels contains \"pii_resource\": deny(..., 'session_tainted_pii_resource')"
- "security.labels contains \"pii_prompt\": deny(..., 'session_tainted_pii_prompt')"
```

**Read this first.** `secret` is checked first. When a session has both
`secret` and another label, the deny message always says `secret`. A deny
message alone cannot prove the second label. Scenarios 22 and 24 therefore read
the labels from Valkey. Scenario 23 can use the message because its prompt
route sets no `secret`.

### 20 · Resource read blocks a tool (`20-resource-taint-tool-deny.sh`)
- **Steps:** S1 Bob reads the resource. S2 Bob calls `send_email` in the same
  session. S3 Bob calls `send_email` in a different session.
- **Expect:** S2 is denied with `session_tainted_secret`. S3 is allowed.
- **Why S3:** it proves the block is tied to the session, not to Bob.

### 22 · Resource post-phase taint (`22-resource-post-taint.sh`)
- **Rule:** the resource route has
  ```yaml
  post_invocation:
    - when: "result != ''"
      do:
        - "taint(pii_resource, session)"
  ```
- **Expect:** `Session labels in Valkey: pii_resource secret`. The deny is
  `session_tainted_secret`, as explained above.
- **Proof:** the Valkey line is the proof, not the deny.

### 23 · Prompt post-phase taint (`23-prompt-post-taint.sh`)
- **Rule:** the prompt route has the same `post_invocation`, with `taint(pii_prompt, session)`
  and no pre-phase taint.
- **Expect:** the email is denied with `session_tainted_pii_prompt`.
- **Why it is the cleanest:** with no `secret` label, the deny can only come
  from the response-based taint.

### 24 · Tool post-phase taint (`24-tool-post-taint.sh`)
- **Rule:** `get_compensation` has `taint(secret, session)` before and
  `taint(pii_tool, session)` after the call when `result != ''`.
- **Expect:** deny `session_tainted_secret`, and Valkey labels `pii_tool secret`.
- **Role:** the baseline. Tool results were always projected, so this is the
  case that works the same on tools, prompts and resources.

### 26 · Prompt taint blocks a tool — end-to-end (`26-prompt-taint-tool-deny.sh`)
- **Steps:** S1 Bob fetches `summarize-report` (session tainted with `pii_prompt`
  via `post_invocation`). S2 Bob calls `send_email` in the same session. S3 Bob
  calls `send_email` in a different session.
- **Expect:** S2 is denied with `session_tainted_pii_prompt`. S3 is allowed.
- **Why it matters:** Scenario 23 proved the `pii_prompt` label is set. This
  scenario proves the full chain end-to-end: prompt taint → tool deny. Unlike
  scenario 20, there is no pre-phase `secret` taint, so the deny can only come
  from the post-phase `pii_prompt` label.
- **Why S3:** it proves the block is tied to the session, not to Bob or the tool.

## Part 4. A field rule on the request (25, 27)

### 25 · `args.uri` rule on a resource (`25-resource-uri-deny.sh`)
- **Rule** on `hr://employees/directory`:
  ```yaml
  - "require(role.hr)"
  - "args.uri == 'hr://employees/directory': deny('employee directory is blocked by URI rule', 'resource_uri_blocked')"
  ```
- **Steps:** S1 Alice (control): denied by `require(role.hr)` at `pre_invocation[0]`,
  which proves the route matched. S2 Bob passes `require` and is denied by the
  URI rule with `resource_uri_blocked`.
- **Why it matters:** the rule reads the request (the resource URI), not only the
  caller's identity.

### 27 · `args.employee_id` rule on a prompt (`27-prompt-arg-deny.sh`)
- **Rule** on `summarize-report`:
  ```yaml
  - "require(role.hr)"
  - "args.employee_id == 'EMP-RESTRICTED': deny('access to this employee record is blocked by policy', 'prompt_arg_blocked')"
  ```
- **Steps:** S1 Alice (control): denied by `require(role.hr)` at `pre_invocation[0]`,
  which proves the route matched. S2 Bob passes `require` and is denied by the
  `employee_id` rule with `prompt_arg_blocked`.
- **Why it matters:** the prompt equivalent of scenario 25. The rule reads a
  prompt argument value, not only the caller's identity.

## Part 5. Identity deny on the compensation resource (28)

### 28 · Resource identity deny (`28-resource-deny.sh`)
- **Who:** Alice (engineer) reads `hr://employees/compensation`.
- **Rule:** the resource route's `require(role.hr)`.
- **Expect:** an error envelope with
  `violation=routes.resource:hr://employees/compensation.pre_invocation[0]`.
- **Proof:** one `rejected by filter` line in `gateway.log`, and **no** request
  in `hr-mcp`. The resource equivalent of scenario 16.

---

## Run and verify everything

`clean-and-verify-demo.sh` cleans, builds, starts, and runs scenarios 15–28. It
prints PASS or FAIL per check and the log line behind each one.

```bash
./clean-and-verify-demo.sh --pause        # asks before it deletes, waits after each step
./clean-and-verify-demo.sh --no-clean     # skip the clean step, reuse the build
GATEWAY_CONFIG=praxis-cel.yaml ./clean-and-verify-demo.sh --no-clean
```

- **The clean step deletes:** the demo's containers, volumes and built images,
  and `gateway/target`. It asks `[y/N]` first.
- **Reading the output:** a `↳` line under a check shows the evidence, from the
  scenario output, `gateway.log`, `hr-mcp`, or Valkey.
- **Logs:** each scenario's full output is in `/tmp/ppe-demo-logs/<scenario>.log`.
- **Expected:** `All checks passed.` on Cedar, CEL and OPA.

## What each log source proves

| Source | Proves | Used in |
|---|---|---|
| Scenario output | The client-visible response (status, violation header, redaction) | all |
| `gateway.log` | The policy denied the request (`rejected by filter`) | 14, 18, 20–23 |
| `hr-mcp` log | What the server received (or did not) | 13, 14, 16, 19 |
| Valkey | Which labels the session carries | 20, 22 |

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| SSN visible in 18 or 19 and `[REGRESSION]` | The gateway runs a policy file without the `result:` rule | Check `ps` for the `-c` config, and that its policy file has the resource and prompt routes |
| `plugin 'audit-log' has no hook matching dispatch context` | The `audit-log` plugin does not declare `cmf.prompt_pre_invoke` and `cmf.resource_pre_fetch` | Declare all three hooks in the plugin block |
| Email sent in 20, 22, 23 or 26 | `send_email` has no deny rule for the label | Add the `secret`, `pii_tool`, `pii_resource`, `pii_prompt` deny rules |
| Gateway exits at start with `missing field 'store'` | `manager-approver` has no `store` | Add `store: { kind: memory }` |

## Limits

- PPE inspects only the first `Resource` part and the first prompt message
  (PPE issue 76). The demo's resource has one entry and its prompt one message,
  so the demo is fully covered.
- List operations (`tools/list`, `prompts/list`, `resources/list`) are not routed
  through policy and have no scenarios.
- Prompt and resource response scenarios (18, 19, 22, 23, 25, 26, 27) depend on
  PPE v0.8.0+ and the Praxis filter (praxis-proxy/praxis#1583). If either
  regresses, they print `[REGRESSION: ...]` and exit 1.
