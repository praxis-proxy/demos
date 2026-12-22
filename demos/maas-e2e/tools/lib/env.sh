# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Shared settings, sourced by every script in tools/ and scenarios/.
# Everything the demo writes at runtime (build scratch, port-forward state,
# try-policy work dirs) lands under work/, which is gitignored.
export KIND_EXPERIMENTAL_PROVIDER=podman

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CLUSTER="${CLUSTER:-maas-ppe}"
# Hard-bound to the kind context: setup and teardown must never operate on a
# cluster other than the one kind creates/deletes by name (a stray current or
# overridden context must not point kubectl elsewhere). kind itself manages
# this context entry in the kubeconfig — up.sh's `kind create cluster` writes
# it, down.sh's `kind delete cluster` removes it — and every kubectl in the
# demo goes through $K below, never through the current context.
CTX="kind-$CLUSTER"
WORK="$DEMO_DIR/work"
BUILD="$WORK/build"
REPOS_DIR="${REPOS_DIR:-$(cd "$DEMO_DIR/../../.." 2>/dev/null && pwd)}"
K="kubectl --context $CTX"
GW_NS=ppe
mkdir -p "$BUILD"

# The keyed proxy's sanctioned Mac-side access: the localhost port-forward
# (kubectl port-forward traffic enters from the node, which the proxy's
# ingress policy does not govern — the toolbox path is correctly blocked,
# PPE being the sole pod-network path). The forward registers in the
# port-forward manager's own PID dir under the manager's own name, so
# `portforward.sh start` reuses it and `stop` cleans it up, and is bound to
# the current cluster context so a second cluster never reads the first's
# debug data.
KEYED_PF_PORT=18088
keyed_forward() { # ensure the forward for THIS cluster; echo the port ("" on failure)
  local pd="$WORK/pf" pidfile="$WORK/pf/keyed-ollama.pid" ctxfile="$WORK/pf/keyed-ollama.ctx"
  mkdir -p "$pd"
  if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile" 2>/dev/null)" 2>/dev/null; then
    if [ -f "$ctxfile" ] && [ "$(cat "$ctxfile" 2>/dev/null)" = "$CLUSTER" ] \
       && curl -s --max-time 2 "http://localhost:$KEYED_PF_PORT/debug/last" >/dev/null 2>&1; then
      echo "$KEYED_PF_PORT"; return
    fi
    # Alive but bound to another cluster (or wedged): kill it, wait the port out.
    kill "$(cat "$pidfile")" 2>/dev/null || true; rm -f "$pidfile" "$ctxfile"
    for i in $(seq 1 20); do
      curl -s --max-time 1 "http://localhost:$KEYED_PF_PORT" >/dev/null 2>&1 || break; sleep 0.2
    done
  fi
  nohup $K -n providers port-forward svc/keyed-ollama "$KEYED_PF_PORT:8080" >"$pd/keyed-ollama.log" 2>&1 &
  echo $! > "$pidfile"; echo "$CLUSTER" > "$ctxfile"; disown 2>/dev/null || true
  for i in $(seq 1 30); do
    curl -s --max-time 2 "http://localhost:$KEYED_PF_PORT/debug/last" >/dev/null 2>&1 && { echo "$KEYED_PF_PORT"; return; }
    kill -0 "$(cat "$pidfile" 2>/dev/null)" 2>/dev/null || break
    sleep 0.2
  done
  echo ""
}
