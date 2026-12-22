#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Mint tokens. Prints the token on stdout.
#   tools/token.sh kc [--user alice|bob|carol|dan|eve|frank] [--grant password|client] [--raw] [--scope S]
#                   Keycloak realm `maas`
#   tools/token.sh kc --fixture wrong-issuer|wrong-audience|expired|bad-signature|garbage [--user U]
#                   negative cases for the JWT leg:
#                     wrong-issuer    valid token from realm `maas-other` (different issuer + keys,
#                                     same user/client names)
#                     wrong-audience  valid token of client `other-client` in realm `maas`: no `aud`
#                                     claim and azp = other-client (serves both the aud and azp negatives)
#                     expired         valid token of client `short-client` (5 s lifespan), printed after
#                                     sleeping EXPIRE_WAIT seconds (default 70: the policy's jwt leeway
#                                     is 60 s; set a smaller leeway_seconds in the config to shorten it)
#                     bad-signature   a real `maas` token with the signature segment replaced
#                                     (well-formed, fails verification)
#                     garbage         not a JWT at all (opaque string)
#   tools/token.sh sa [NAME] [--ns maas-demo] [--aud a,b]
#                   Kubernetes ServiceAccount token (default demo-sa, audiences
#                   https://kubernetes.default.svc,maas-default-gateway-sa)
# ALL output is the BARE token (never a "Bearer ..." string): the caller wraps
# it — tools/call.sh --kc/--oidc sends it bare in X-Oidc-Token (the demo's
# header convention), --kc-bearer/--bearer as Authorization: Bearer.
# Keycloak tokens are minted from inside the cluster so `iss` is the pinned
# http://keycloak.keycloak.svc.cluster.local:8080/realms/maas
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/lib/env.sh"
KIND_="${1:-kc}"; [ $# -gt 0 ] && shift
case "$KIND_" in
kc)
  USER_=alice GRANT=password RAW=0 SCOPE="" CLIENT=maas-client SECRET=maas-client-secret REALM=maas FIXTURE=""
  while [ $# -gt 0 ]; do case "$1" in
    --user) USER_="$2"; shift 2;; --grant) GRANT="$2"; shift 2;; --raw) RAW=1; shift;; --scope) SCOPE="$2"; shift 2;;
    --realm) REALM="$2"; shift 2;; --client) CLIENT="$2"; shift 2;; --secret) SECRET="$2"; shift 2;;
    --fixture) FIXTURE="$2"; shift 2;;
    *) echo "unknown arg $1" >&2; exit 2;; esac; done
  case "$FIXTURE" in
    "") ;;
    wrong-issuer) REALM=maas-other;;
    wrong-audience) CLIENT=other-client SECRET=other-client-secret;;
    expired) CLIENT=short-client SECRET=short-client-secret;;
    bad-signature) T="$("$0" kc --user "$USER_")"; echo "${T%.*}.AAAAbadsignatureAAAAbadsignatureAAAAbadsignatureAAAA"; exit 0;;
    garbage) echo "not-a-jwt-just-an-opaque-string"; exit 0;;
    *) echo "unknown fixture $FIXTURE" >&2; exit 2;;
  esac
  ARGS=(-sS --fail-with-body "http://keycloak.keycloak.svc.cluster.local:8080/realms/$REALM/protocol/openid-connect/token"
        --data-urlencode "client_id=$CLIENT" --data-urlencode "client_secret=$SECRET")
  if [ "$GRANT" = client ]; then ARGS+=(--data-urlencode grant_type=client_credentials)
  else ARGS+=(--data-urlencode grant_type=password --data-urlencode "username=$USER_" --data-urlencode "password=${USER_}-password"); fi
  [ -n "$SCOPE" ] && ARGS+=(--data-urlencode "scope=$SCOPE")
  OUT="$($K -n toolbox exec deploy/toolbox -- curl "${ARGS[@]}")"
  if [ "$FIXTURE" = expired ]; then sleep "${EXPIRE_WAIT:-70}"; fi
  if [ "$RAW" = 1 ]; then echo "$OUT"; else echo "$OUT" | jq -r .access_token; fi;;
sa)
  NAME=demo-sa NS=maas-demo AUD="https://kubernetes.default.svc,maas-default-gateway-sa"
  [ $# -gt 0 ] && [[ "$1" != --* ]] && { NAME="$1"; shift; }
  while [ $# -gt 0 ]; do case "$1" in --ns) NS="$2"; shift 2;; --aud) AUD="$2"; shift 2;; *) echo "unknown arg $1" >&2; exit 2;; esac; done
  AA=(); IFS=, read -ra A <<< "$AUD"; for a in "${A[@]}"; do AA+=(--audience "$a"); done
  $K -n "$NS" create token "$NAME" "${AA[@]}" --duration 1h;;
*) sed -n 2,12p "$0"; exit 2;;
esac
