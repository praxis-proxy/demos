#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Mac-side access via kubectl port-forward. Usage: tools/portforward.sh start|stop|status
#   gateway (praxis-ai) http://localhost:18080   curl -H "Authorization: Bearer sk-oai-gold-alice" localhost:18080/maas-api/v1/whoami
#   keycloak             http://localhost:18082   admin/admin; realm maas (a token's `iss` is the in-cluster URL)
#   mock-maas            http://localhost:18083   /debug/calls /debug/subscriptions
#   mock-model           http://localhost:18085   /debug/last
#   ollama-a / -b        http://localhost:18086 / 18087
#   keyed-ollama         http://localhost:18088   /debug/last (needs the provider key for anything else)
#   gateway metrics      http://localhost:19902
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/lib/env.sh"
PD="$WORK/pf"; mkdir -p "$PD"
fwd() { # name ns svc local remote
  if [ -f "$PD/$1.pid" ] && kill -0 "$(cat "$PD/$1.pid")" 2>/dev/null; then echo "$1 already running"; return; fi
  nohup $K -n "$2" port-forward "svc/$3" "$4:$5" >"$PD/$1.log" 2>&1 &
  echo $! > "$PD/$1.pid"; echo "$1 -> localhost:$4"
}
case "${1:-status}" in
  start)
    fwd gateway ppe ppegw 18080 8080
    fwd keycloak keycloak keycloak 18082 8080
    fwd mock-maas maas mock-maas 18083 8080
    fwd mock-model providers mock-model 18085 8080
    fwd ollama-a providers ollama-a 18086 11434
    fwd ollama-b providers ollama-b 18087 11434
    fwd keyed-ollama providers keyed-ollama 18088 8080
    fwd metrics ppe ppegw 19902 9902 ;;
  stop) for f in "$PD"/*.pid; do [ -f "$f" ] && kill "$(cat "$f")" 2>/dev/null || true; rm -f "$f"; done; echo stopped ;;
  status) for f in "$PD"/*.pid; do [ -f "$f" ] && echo "$(basename "$f" .pid): $(kill -0 "$(cat "$f")" 2>/dev/null && echo up || echo dead)"; done ;;
  *) sed -n 2,12p "$0" ;;
esac
