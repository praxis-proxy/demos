#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# In-cluster request via the toolbox pod. Prints "HTTP <code>" then the body;
# exit 0 on 2xx.
#   tools/call.sh TARGET [credential] [--path /x] [--chat MODEL [--prompt TEXT] [--max-tokens N] [--stream]] [-- curl args...]
#
# TARGET   gateway       the praxis-ai gateway (ppegw)  http://ppegw.ppe:8080
#          backend       httpbin direct                http://httpbin.providers:8000
#          ollama-a | ollama-b       the ollama pods   http://ollama-X.providers:11434 (keyless;
#                        the shipped NetworkPolicies admit only the gateway/keyed-ollama pods,
#                        so direct toolbox calls are blocked; the port-forward opt-in still works)
#          keyed-ollama  keyed proxy in front of ollama-b http://keyed-ollama.providers:8080
#                        (401 without a provider key; /debug/last, /debug/reset)
#          mock-model    deterministic usage           http://mock-model.providers:8080
#                        (/debug/last shows the credentials that arrived)
#          maas-api      mock MaaS API                 http://mock-maas.maas:8080
# credential (one of; default none)
#   --alice|--bob (gold) --carol|--dan (silver) --eve|--frank (free) --revoked --invalid   API keys as Bearer
#   (aliases: --gold=alice, --gold2=bob, --silver=carol, --silver2=dan, --free=eve, --free2=frank)
#   --key KEY                       arbitrary API key as Bearer
#   --xkey KEY                      arbitrary API key in the x-api-key header
#   --kc USER[:FIXTURE]             Keycloak access token for USER (alice|bob|carol|dan|eve|frank),
#                                   optionally a negative fixture (wrong-issuer|wrong-audience|
#                                   expired|bad-signature|garbage; see tools/token.sh). Sent per the
#                                   demo's header convention: the BARE token in `X-Oidc-Token`
#                                   (no scheme, no Authorization header).
#   --kc-bearer USER[:FIXTURE]      the same token, always as Authorization: Bearer (the
#                                   real-world spelling the composition gap is about)
#   --oidc TOKEN | --kc-token TOKEN a literal token as the bare X-Oidc-Token header value
#   --sa [NAME]                     Kubernetes ServiceAccount token (default demo-sa) as Bearer
#   --bearer TOKEN                  literal Bearer token
#   --none
# Other: --method M, --data BODY, --path P (default /maas-api/v1/whoami on the gateway),
#        --chat MODEL builds POST /v1/chat/completions; QUIET=1 prints only the code;
#        HEADERS=1 also prints response headers.
# Examples: tools/call.sh gateway --gold
#           tools/call.sh gateway --silver --chat qwen2.5:0.5b
#           tools/call.sh gateway --gold -- -H 'X-MaaS-Username: spoof'
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/lib/env.sh"
TARGET="${1:?target: gateway|backend|ollama-a|ollama-b|keyed-ollama|mock-model|maas-api}"; shift
HDR=() PATH_="" METHOD="" DATA="" CHAT="" PROMPT="Say hello in five words." MAXTOK=16 STREAM=false
while [ $# -gt 0 ]; do
  case "$1" in
    --alice|--gold) HDR+=(-H "Authorization: Bearer sk-oai-gold-alice"); shift;;
    --bob|--gold2) HDR+=(-H "Authorization: Bearer sk-oai-gold-bob"); shift;;
    --carol|--silver) HDR+=(-H "Authorization: Bearer sk-oai-silver-carol"); shift;;
    --dan|--silver2) HDR+=(-H "Authorization: Bearer sk-oai-silver-dan"); shift;;
    --eve|--free) HDR+=(-H "Authorization: Bearer sk-oai-free-eve"); shift;;
    --frank|--free2) HDR+=(-H "Authorization: Bearer sk-oai-free-frank"); shift;;
    --revoked) HDR+=(-H "Authorization: Bearer sk-oai-revoked"); shift;;
    --invalid) HDR+=(-H "Authorization: Bearer sk-oai-invalid-000000000000000000000000"); shift;;
    --key) HDR+=(-H "Authorization: Bearer $2"); shift 2;;
    --xkey) HDR+=(-H "x-api-key: $2"); shift 2;;
    --kc|--kc-bearer)
      u="${2%%:*}"; fx=""; [[ "$2" == *:* ]] && fx="${2#*:}"
      tok="$("$HERE/token.sh" kc --user "$u" ${fx:+--fixture "$fx"})"
      if [ "$1" = --kc-bearer ]; then HDR+=(-H "Authorization: Bearer $tok"); else HDR+=(-H "X-Oidc-Token: $tok"); fi
      shift 2;;
    --oidc|--kc-token) HDR+=(-H "X-Oidc-Token: $2"); shift 2;;
    --sa) if [ $# -gt 1 ] && [[ "$2" != -* ]]; then n="$2"; shift; else n=demo-sa; fi; HDR+=(-H "Authorization: Bearer $("$HERE/token.sh" sa "$n")"); shift;;
    --bearer) HDR+=(-H "Authorization: Bearer $2"); shift 2;;
    --none) shift;;
    --path) PATH_="$2"; shift 2;;
    --method) METHOD="$2"; shift 2;;
    --data) DATA="$2"; shift 2;;
    --chat) CHAT="$2"; shift 2;;
    --prompt) PROMPT="$2"; shift 2;;
    --max-tokens) MAXTOK="$2"; shift 2;;
    --stream) STREAM=true; shift;;
    --) shift; break;;
    *) break;;
  esac
done
case "$TARGET" in
  gateway)      BASE="http://ppegw.ppe.svc.cluster.local:8080"; DEF=/maas-api/v1/whoami;;
  backend)      BASE="http://httpbin.providers.svc.cluster.local:8000"; DEF=/headers;;
  ollama-a)     BASE="http://ollama-a.providers.svc.cluster.local:11434"; DEF=/v1/models;;
  ollama-b)     BASE="http://ollama-b.providers.svc.cluster.local:11434"; DEF=/v1/models;;
  keyed-ollama) BASE="http://keyed-ollama.providers.svc.cluster.local:8080"; DEF=/debug/last;;
  mock-model)   BASE="http://mock-model.providers.svc.cluster.local:8080"; DEF=/debug/last;;
  maas-api)     BASE="http://mock-maas.maas.svc.cluster.local:8080"; DEF=/health;;
  *) echo "bad target $TARGET" >&2; exit 2;;
esac
if [ -n "$CHAT" ]; then
  PATH_="${PATH_:-/v1/chat/completions}"; METHOD="${METHOD:-POST}"
  DATA="$(jq -nc --arg m "$CHAT" --arg p "$PROMPT" --argjson n "$MAXTOK" --argjson s "$STREAM" \
    '{model:$m,messages:[{role:"user",content:$p}],max_tokens:$n,stream:$s} + (if $s then {stream_options:{include_usage:true}} else {} end)')"
  HDR+=(-H "Content-Type: application/json")
fi
PATH_="${PATH_:-$DEF}"
ARGS=(-sS -m "${TIMEOUT:-120}" -w '\n__CODE__%{http_code}')
[ -n "$METHOD" ] && ARGS+=(-X "$METHOD")
[ -n "$DATA" ] && ARGS+=(--data "$DATA")
[ "${HEADERS:-0}" = 1 ] && ARGS+=(-i)
OUT="$($K -n toolbox exec deploy/toolbox -- curl "${ARGS[@]}" ${HDR[@]+"${HDR[@]}"} "$@" "$BASE$PATH_" 2>&1)"; EXEC_RC=$?
CODE="${OUT##*__CODE__}"; BODY="${OUT%$'\n'__CODE__*}"
if [ "${QUIET:-0}" = 1 ]; then echo "$CODE"; else echo "HTTP $CODE"; echo "$BODY"; fi
# The execution status is independent of the HTTP status: a curl/kubectl
# failure (truncated body, exec error) must fail the call even when the
# partial output still ends in a __CODE__2xx marker.
if [ "$EXEC_RC" != 0 ]; then
  echo "request execution failed (exit $EXEC_RC)" >&2
  exit "$EXEC_RC"
fi
[[ "$CODE" == 2* ]]
