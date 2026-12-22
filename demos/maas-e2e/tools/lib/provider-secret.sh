# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Provider Secret helpers (source after lib/env.sh). The contract is recorded
# in config/manifests/provider-secret.md: Secret ppe/provider-credentials,
# keys llama_default (the standard tier's key) and llama_premium (the gold
# tier's key), every value a fake demo key with NO trailing newline, mounted
# read-only at /run/secrets/ppe on the gateway pod.
PROVIDER_SECRET=provider-credentials
PROVIDER_KEY_DEFAULTS=("llama_default=sk-mock-llama-default-0001" "llama_premium=sk-mock-llama-premium-0001")

# Set one key (create the Secret if absent), leaving every other key untouched.
set_provider_secret_key() { # key value [expected] — with expected, an
  # atomic test-and-replace: the JSON Patch's test op fails (HTTP 422,
  # nonzero exit, Secret untouched) unless /data/<key> still holds the
  # expected value, so a rotation racing this write cannot be clobbered.
  local b64; b64="$(printf '%s' "$2" | base64 | tr -d '\n')"
  if [ $# -ge 3 ] && [ -n "$3" ]; then
    local exp; exp="$(printf '%s' "$3" | base64 | tr -d '\n')"
    $K -n ppe patch secret "$PROVIDER_SECRET" --type json -p "[{\"op\":\"test\",\"path\":\"/data/$1\",\"value\":\"$exp\"},{\"op\":\"replace\",\"path\":\"/data/$1\",\"value\":\"$b64\"}]" >/dev/null
    return
  fi
  if $K -n ppe get secret "$PROVIDER_SECRET" >/dev/null 2>&1; then
    $K -n ppe patch secret "$PROVIDER_SECRET" --type merge -p "{\"data\":{\"$1\":\"$b64\"}}" >/dev/null
  else
    $K get ns ppe >/dev/null 2>&1 || $K create ns ppe >/dev/null
    printf '%s' "$2" | $K -n ppe create secret generic "$PROVIDER_SECRET" --from-file="$1=/dev/stdin" >/dev/null
  fi
}

# Ensure BOTH default keys exist; an existing key (e.g. a rotated value) is
# never overwritten. Prints what it staged. The policy engine resolves every
# declared secret at load, so a missing key would fail the rollout — the
# redeploy runs this before every rollout for exactly that reason.
ensure_provider_secret() {
  local kv key val
  for kv in "${PROVIDER_KEY_DEFAULTS[@]}"; do
    key="${kv%%=*}"; val="${kv#*=}"
    if $K -n ppe get secret "$PROVIDER_SECRET" -o json 2>/dev/null | jq -e --arg k "$key" '.data[$k] // empty' >/dev/null; then continue; fi
    set_provider_secret_key "$key" "$val"; echo "[secret] staged $key in ppe/$PROVIDER_SECRET"
  done
}
