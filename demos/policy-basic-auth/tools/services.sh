#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Start or stop a mock service.
#
#   tools/services.sh start|stop app|verify
set -euo pipefail

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$DEMO_DIR"
mkdir -p out

usage() { echo "usage: $0 start|stop app|verify" >&2; exit 2; }

case "${2:-}" in
  app) port=9140 ;;
  verify) port=9141 ;;
  *) usage ;;
esac
pidfile="out/$2.pid"
listening() { curl -s --max-time 1 -o /dev/null "http://127.0.0.1:$port/_requests"; }

case "$1" in
  start)
    if listening; then
      echo "port $port is already in use" >&2
      exit 1
    fi
    nohup python3 services/services.py "$2" >"out/$2.log" 2>&1 &
    pid=$!
    echo "$pid" >"$pidfile"
    for _ in $(seq 1 50); do
      listening && exit 0
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
    echo "$2 did not come up; see out/$2.log" >&2
    exit 1
    ;;
  stop)
    [ -f "$pidfile" ] || exit 0
    pid="$(cat "$pidfile")"
    rm -f "$pidfile"
    kill "$pid" 2>/dev/null || exit 0
    for _ in $(seq 1 50); do
      kill -0 "$pid" 2>/dev/null || exit 0
      sleep 0.1
    done
    echo "$2 (pid $pid) did not exit" >&2
    exit 1
    ;;
  *) usage ;;
esac
