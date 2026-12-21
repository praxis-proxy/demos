# The provider Secret — a script-owned contract, not a manifest

The provider credential Secret is created and mutated by the demo's scripts, not by a manifest. This file records the contract the policy document and the scripts rely on, so a reader of `config/` alone has the full picture.

## The Secret

| Field | Value |
| :--- | :--- |
| Name / namespace | `provider-credentials` / `ppe` |
| Key 1 | `llama_default` |
| Key 1 value | `sk-mock-llama-default-0001` (fake demo key; **no trailing newline**) — the standard tier's key: silver binds it on the credentialed route (the headline flow; `tools/rotate-secret.sh` rotates it) |
| Key 2 | `llama_premium` |
| Key 2 value | `sk-mock-llama-premium-0001` (fake demo key; **no trailing newline**) — the gold tier's key: gold binds it on the SAME route and reference (the entitlement selects the key) |
| Mount | read-only at `/run/secrets/ppe` on the gateway pod (so the files are `/run/secrets/ppe/llama_default` and `/run/secrets/ppe/llama_premium`) |
| Created by | `tools/redeploy.sh` (only if absent — it must ensure BOTH keys exist, including on a Secret created before the second key was part of the contract; creating the object alone is not enough) |
| Rotated by | `tools/rotate-secret.sh [VALUE]` — rewrites the Secret and waits for the kubelet projection (≈ 70 s); prints the pod start time before/after (no restart). `KEY=llama_premium` rotates the gold key. |

Any two distinct fake values work — the keyed proxy validates against whatever the Secret currently holds, and the `/debug/last` fingerprints are computed from the values. What the contract fixes is the two KEY NAMES, the no-trailing-newline rule, and the single Secret.

**Load-time resolution:** the policy engine resolves every declared `secrets.values` entry at load — a missing key FAILS the load (`secret llama_default via provider files: llama_default resolved to nothing`), so both keys must be staged before any rollout (the redeploy script stages them; `tools/try-policy.sh` stages dummy files for offline loads).

## How the policy names it

`config/ppe.yaml` declares:

```yaml
secrets:
  providers:
    files: { kind: file, base_dir: /run/secrets/ppe }
  values:
    llama_default: { provider: files, ref: llama_default }
    llama_premium: { provider: files, ref: llama_premium }
```

and the routed-credential `mapping:` rows — **two rows sharing ONE reference** — pair the SAME Kubernetes Secret reference `kubernetes_secret: { name: provider-credentials, namespace: ppe, key: llama_default }` with the declared names `llama_default` and `llama_premium`, each presented as `{ api_key: x-api-key }` toward `clusters: [keyed-ollama]`. The publisher's `llama3.2` candidate declares that one reference; the per-tier Subscription `credentials` (gold `[llama_premium]`, silver `[llama_default]`, free `[]`) select which declared value binds.

Three known, expected consequences of this mount shape:

- **Whitespace rule**: the `file` provider strips exactly ONE trailing newline; the Secret's values carry none, so a value ending in a blank line would refuse every use with `credential.secret_unavailable`.
- **`credential_reference_unpaired` load warning** (one per row): the mounted file paths (`llama_default`, `llama_premium`) do not end in the reference's `<secret-name>/<key>` (`provider-credentials/llama_default`), so the load warns that the engine cannot check each ref/secret pairing — a known limit of the routed-credential design. Both rows carry the SAME reference but pair different secrets — exactly the shape the warning exists for (the pairing is auditable here, by convention); the warnings are informational and expected.
- **Missing keys refuse at LOAD** (see above); a rotation never leaves a missing key (it rewrites an existing one).

## The keyed proxy's view

The `keyed-ollama` proxy (in front of ollama-b) validates the bound `x-api-key`/Bearer against the **current values of every key in this Secret**, read live through the Kubernetes API (1 s cache; a rotated value is accepted immediately, the previous value for another 150 s while the gateway's mounted copy catches up) — so BOTH tier values are valid keys at the proxy, and its `/debug/last` fingerprints distinguish which one a given bind carried.

## Why no manifest here

`tools/redeploy.sh` applies every YAML/JSON in this directory before deploying. A manifest re-declaring the Secret would silently **revert a rotated key** on the next redeploy, so the resource stays with the scripts that own its lifecycle.

