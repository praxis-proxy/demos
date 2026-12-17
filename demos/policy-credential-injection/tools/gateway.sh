#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Build, start or stop the gateway.
#
#   tools/gateway.sh build            install praxis-ai at gateway/REV
#   tools/gateway.sh start [config]   default config/praxis.yaml
#   tools/gateway.sh stop
#
# Each start copies config/secrets to out/secrets, the file provider's
# base_dir, so a scenario can rotate a key there. METERING_TOKEN overrides the
# credential sent to the metering service.
set -euo pipefail

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$DEMO_DIR/gateway/bin/praxis-ai"
STAMP="$DEMO_DIR/gateway/bin/.rev"
REPO="https://github.com/araujof/praxis-ai"
PIDFILE="$DEMO_DIR/out/gateway.pid"
LOG="$DEMO_DIR/out/gateway.log"
cd "$DEMO_DIR"
mkdir -p out

listening() { curl -s -o /dev/null http://127.0.0.1:8098/; }

build() {
  local rev
  rev="$(tr -d '[:space:]' <gateway/REV)"
  if [ -x "$BIN" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$rev" ]; then
    return 0
  fi
  echo "Building praxis-ai at ${rev:0:8} (several minutes the first time)"
  CARGO_TARGET_DIR="$DEMO_DIR/gateway/target" cargo install --quiet --locked --force \
    --git "$REPO" --rev "$rev" praxis-ai-proxy --bin praxis-ai --root "$DEMO_DIR/gateway"
  echo "$rev" >"$STAMP"
}

stop() {
  [ -f "$PIDFILE" ] || return 0
  local pid
  pid="$(cat "$PIDFILE")"
  rm -f "$PIDFILE"
  kill "$pid" 2>/dev/null || return 0
  for _ in $(seq 1 100); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
  done
  echo "gateway (pid $pid) did not exit" >&2
  return 1
}

start() {
  stop
  if listening; then
    echo "port 8098 is already in use" >&2
    return 1
  fi
  rm -rf out/secrets
  cp -R config/secrets out/secrets
  METERING_TOKEN="${METERING_TOKEN:-metering-service-demo-token}" RUST_LOG=info \
    nohup "$BIN" -c "${1:-config/praxis.yaml}" >"$LOG" 2>&1 &
  local pid=$!
  echo "$pid" >"$PIDFILE"
  for _ in $(seq 1 100); do
    listening && return 0
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  rm -f "$PIDFILE"
  echo "gateway did not come up:" >&2
  tail -20 "$LOG" >&2
  return 1
}

case "${1:-}" in
  build) build ;;
  start) start "${2:-}" ;;
  stop) stop ;;
  *) echo "usage: $0 build | start [config] | stop" >&2; exit 2 ;;
esac
