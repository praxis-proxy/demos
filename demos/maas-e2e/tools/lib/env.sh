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
