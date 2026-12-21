# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Shared settings, sourced by every script in tools/ and scenarios/.
# Everything the demo writes at runtime (build scratch, port-forward state,
# try-policy work dirs) lands under work/, which is gitignored.
export KIND_EXPERIMENTAL_PROVIDER=podman

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CLUSTER="${CLUSTER:-maas-ppe}"
CTX="${KUBE_CONTEXT:-kind-$CLUSTER}"
WORK="$DEMO_DIR/work"
BUILD="$WORK/build"
REPOS_DIR="${REPOS_DIR:-$(cd "$DEMO_DIR/../../.." 2>/dev/null && pwd)}"
K="kubectl --context $CTX"
GW_NS=ppe
mkdir -p "$BUILD"
