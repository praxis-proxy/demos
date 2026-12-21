#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Load a host-cached image into the Kind node when the node does not have it
# yet (saves big pulls such as ollama). Silent no-op when the host does not
# have the image (the node pulls it itself).
# Usage: preload-image.sh <image-ref>...
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/env.sh"
NODE="$CLUSTER-control-plane"; T="$BUILD"; mkdir -p "$T"
for img in "$@"; do
  podman image exists "$img" 2>/dev/null || { echo "[preload] $img not cached on host; node will pull"; continue; }
  if podman exec "$NODE" crictl images 2>/dev/null | awk '{print $1":"$2}' | grep -qx "${img#docker.io/}\|$img\|docker.io/${img#docker.io/}"; then echo "[preload] $img already in node"; continue; fi
  echo "[preload] loading $img into $NODE"
  f="$T/preload.tar"; podman save -o "$f" "$img" >/dev/null && command kind load image-archive "$f" --name "$CLUSTER" >/dev/null; rm -f "$f"
done
