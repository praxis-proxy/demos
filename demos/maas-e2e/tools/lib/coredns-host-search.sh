#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Make CoreDNS answer the host's extra DNS search domains (e.g. a corporate
# VPN's search list) with NXDOMAIN at once.
#
# Why: Kind pods inherit the Podman VM's search domains and use `ndots:5`, so a
# lookup of `keycloak.keycloak.svc.cluster.local` also queries
# `keycloak.keycloak.svc.cluster.local.<host-domain>`. When that domain's DNS
# server is unreachable (VPN off, stale VM resolv.conf), the query hangs for
# 5 s — longer than the policy engine's request-path refresh budget — and
# shows up as "request timed out". Idempotent: rewrites only the block after
# the marker line.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/env.sh"
NODE="${NODE:-$CLUSTER-control-plane}"
MARKER="# --- host search domains answered locally (managed by tools/lib/coredns-host-search.sh) ---"

domains=$(podman exec "$NODE" sh -c 'sed -n "s/^search //p" /etc/resolv.conf' | tr ' ' '\n' \
  | grep -vE '^(dns\.podman|cluster\.local|.*\.cluster\.local)?$' || true)

base=$($K -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' | sed "/^# Host search domains that are unreachable/,\$d; /^$(printf '%s' "$MARKER" | sed 's/[][\/.*^$]/\\&/g')\$/,\$d")
corefile="$base"
if [ -n "$domains" ]; then
  corefile+=$'\n'"$MARKER"
  for d in $domains; do
    corefile+=$'\n'"$d:53 {"$'\n'"    errors"$'\n'"    template ANY ANY {"$'\n'"        rcode NXDOMAIN"$'\n'"    }"$'\n'"}"
  done
fi

current=$($K -n kube-system get cm coredns -o jsonpath='{.data.Corefile}')
if [ "$current" = "$corefile" ]; then echo "[coredns] up to date (${domains:-no extra search domains})"; exit 0; fi
$K -n kube-system create cm coredns --from-literal=Corefile="$corefile" --dry-run=client -o yaml | $K replace -f - >/dev/null
$K -n kube-system rollout restart deploy/coredns >/dev/null
$K -n kube-system rollout status deploy/coredns --timeout=90s >/dev/null
echo "[coredns] answering locally: $(echo $domains)"
