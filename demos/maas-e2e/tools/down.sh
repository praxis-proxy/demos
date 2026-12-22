#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Tear down: stop the port-forwards and delete the Kind cluster (everything
# in it).
#   tools/down.sh          delete cluster + stop port-forwards (keeps work/build
#                          and the podman cache => fast rebuilds)
#   PURGE=1 tools/down.sh  also drop work/ and the images this demo built
#                          (matched by the maas.praxis-ai build label — nothing
#                          else). Podman's build caches are machine-wide and
#                          NOT touched; to reclaim them, run
#                          `podman image prune --build-cache` yourself.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/lib/env.sh"
"$HERE/portforward.sh" stop 2>/dev/null || true
# Check the deletion before purging or reporting success: a failed delete
# must leave work/ intact and exit nonzero.
if ! kind delete cluster --name "$CLUSTER"; then
  echo "kind delete cluster $CLUSTER failed; work/ left intact — re-run tools/down.sh" >&2
  exit 1
fi
if [ "${PURGE:-0}" = 1 ]; then
  rm -rf "$WORK"
  # Only what this demo built, by the label the build stamps on every image.
  # Never `podman builder prune -af` / `podman image prune -af` here: on
  # Podman those remove EVERY image no container is using — the user's other
  # projects' images included.
  podman images --filter label=maas.praxis-ai --format '{{.Repository}}:{{.Tag}}' \
    | xargs -r podman rmi -f 2>/dev/null || true
fi
echo "environment removed"
