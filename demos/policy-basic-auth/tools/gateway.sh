#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Start or stop the gateway.
#
#   tools/gateway.sh start [config]   default out/praxis.yaml
#   tools/gateway.sh stop
#
# start copies config/ into out/ first, so the gateway reads only working
# copies a scenario may edit, and every start begins from the committed files.
# RUST_LOG sets the log level, info by default.
set -euo pipefail

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$DEMO_DIR/gateway/target/release/policy-basic-auth-gateway"
PIDFILE="$DEMO_DIR/out/gateway.pid"
LOG="$DEMO_DIR/out/gateway.log"
cd "$DEMO_DIR"
mkdir -p out

listening() { curl -s --max-time 1 -o /dev/null http://127.0.0.1:8098/; }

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
  cp config/praxis.yaml config/policy.yaml config/htpasswd config/users.yaml out/
  RUST_LOG="${RUST_LOG:-info}" nohup "$BIN" -c "${1:-out/praxis.yaml}" >"$LOG" 2>&1 &
  local pid=$!
  echo "$pid" >"$PIDFILE"
  for _ in $(seq 1 100); do
    listening && return 0
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  echo "gateway did not come up:" >&2
  tail -20 "$LOG" >&2
  return 1
}

case "${1:-}" in
  start) start "${2:-}" ;;
  stop) stop ;;
  *) echo "usage: $0 start [config] | stop" >&2; exit 2 ;;
esac
