#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Offline load test of a PPE policy document (+ host config) with the built
# gateway image: `praxis-ai --validate`. Constructs the filters, so it
# reproduces policy load errors without a cluster.
#   tools/try-policy.sh config/ppe.yaml [HOST_CONFIG]     HOST_CONFIG defaults to config/praxis.yaml
# The host config's policy.config_path is rewritten to the mounted file. Exit
# 0 = loads; the error text is printed. WARN lines are filtered out (use
# WARN=1 to see the full validation tail).
#   IMAGE_NAME=<built image> (default maas-e2e-gateway)
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/lib/env.sh"
POLICY="${1:?policy file}"; HOST="${2:-$DEMO_DIR/config/praxis.yaml}"; IMAGE_NAME="${IMAGE_NAME:-maas-e2e-gateway}"
TAG="$(cat "$BUILD/.last-tag-$IMAGE_NAME")"
W="$(mktemp -d "$WORK/try.XXXXXX")"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/policy" "$W/secrets" "$W/sa"; printf dummy-reviewer-token > "$W/sa/token"; for k in llama_default llama_premium; do printf '%s' sk-mock-validate > "$W/secrets/$k"; done
cp "$POLICY" "$W/policy/$(basename "$POLICY")"
sed -E "s#(config_path: ).*#\1/etc/praxis/policy/$(basename "$POLICY")#" "$HOST" > "$W/config.yaml"
# an array, not a string: the filter is expanded as a command, so the WARN
# pattern must not arrive as literal quote characters (unquoted $FILTER
# word-splitting would hand grep `"` and `WARN` as FILE arguments)
if [ "${WARN:-0}" = 1 ]; then FILTER=(cat); else FILTER=(grep -v " WARN "); fi
podman run --rm -v "$W/config.yaml:/etc/praxis/config.yaml:ro" -v "$W/policy:/etc/praxis/policy:ro" -v "$W/secrets:/run/secrets/ppe:ro" -v "$W/sa:/var/run/secrets/kubernetes.io/serviceaccount:ro" \
  "localhost/$IMAGE_NAME:$TAG" --validate -c /etc/praxis/config.yaml 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | "${FILTER[@]}" ; rc=${PIPESTATUS[0]}
[ "$rc" = 0 ] && echo "LOADS OK: $POLICY" || echo "LOAD FAILED (exit $rc): $POLICY"
exit "$rc"
