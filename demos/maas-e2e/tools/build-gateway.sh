#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# Build the demo gateway image: `praxis-ai` (the praxis-ai-proxy binary) from
# a copy of a praxis-ai checkout at the revision in gateway/REV, which pulls
# Praxis core (git, locked to gateway/PRAXIS_REV) and the released PPE
# (crates.io praxis-policy) transitively. The source checkout is only read
# (git archive of the pinned revision); nothing is built in it.
#
#   tools/build-gateway.sh                 -> localhost/maas-e2e-gateway:<tag>, kind-loaded
#   PRAXIS_AI_REPO=<tree> tools/build-gateway.sh
#   IMAGE_NAME=<name> NO_LOAD=1 BUILD_DNS=1.1.1.1 GATEWAY_FEATURES=... GATEWAY_PROFILE=dev
#
# Three scratch edits are applied to the copy, each only while still needed
# (praxis-ai main lagging the released PPE; the build info records which were
# applied vs passed on, and they self-retire when praxis-ai catches up):
#   1. ppe pin: praxis-ai's workspace `ppe` pin must equal the version Praxis
#      core requires, and its committed [patch.crates-io] praxis-policy = git
#      entry plus Cargo.lock resolve a stale pre-0.9.0 PPE. Set the pin to
#      Praxis's, drop the git patch -> exactly one released praxis-policy.
#   2. praxis-filter feature `policy-builtins`: praxis-ai's `policy-engine`
#      feature lists the stable builtins one by one and misses kubernetes
#      TokenReview/SAR, basic auth and the in-process ratelimit/limitador.
#   3. Cargo.lock: `cargo update -p praxis-proxy-core --precise <gateway/PRAXIS_REV>`
#      so the lock follows the pinned Praxis commit (the committed lock pins
#      an older one without the token-rate-limit hooks the policy uses).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/lib/env.sh"
PRAXIS_AI_REPO="${PRAXIS_AI_REPO:-$REPOS_DIR/praxis-ai}"
PRAXIS_REPO="${PRAXIS_REPO:-$REPOS_DIR/praxis}"
IMAGE_NAME="${IMAGE_NAME:-maas-e2e-gateway}"
FEATURES="${GATEWAY_FEATURES:-full}"
PROFILE="${GATEWAY_PROFILE:-release}"
B="$BUILD/praxis-ai2"; rm -rf "$B"; mkdir -p "$B/praxis-ai"

AI_REV="$(tr -d '[:space:]' <"$DEMO_DIR/gateway/REV")"
PRAXIS_REV="$(tr -d '[:space:]' <"$DEMO_DIR/gateway/PRAXIS_REV")"
# Accept any Git checkout form (a linked worktree's .git is a FILE, so a -d
# test rejects it); `git archive` works for both.
git -C "$PRAXIS_AI_REPO" rev-parse --git-dir >/dev/null 2>&1 || { echo "praxis-ai checkout not found at $PRAXIS_AI_REPO" >&2; \
  echo "clone praxis-proxy/ai and point PRAXIS_AI_REPO at it (the build reads revision $AI_REV)" >&2; exit 1; }
git -C "$PRAXIS_AI_REPO" archive "$AI_REV" | tar -x -C "$B/praxis-ai"
T="$B/praxis-ai/Cargo.toml"
APPLIED=""; PASSED=""

# The ppe version Praxis core requires at the pinned revision. Fall back to
# the recorded value when no praxis checkout is at hand (the documented
# prerequisites ship only praxis-ai; the build works either way, only the
# message differs). The probe must not abort the script under set -e.
WANT_PPE=""
if git -C "$PRAXIS_REPO" rev-parse --git-dir >/dev/null 2>&1; then
  WANT_PPE="$(git -C "$PRAXIS_REPO" show "$PRAXIS_REV:Cargo.toml" 2>/dev/null | sed -n 's/^ppe = { version = "\([^"]*\)".*/\1/p' | head -1)" || true
fi
if [ -z "$WANT_PPE" ]; then
  WANT_PPE="0.9.0"
  echo "[build] note: reading the ppe pin from $PRAXIS_REPO failed; using the recorded $WANT_PPE"
fi
HAVE_PPE="$(sed -n 's/^ppe = { version = "\([^"]*\)".*/\1/p' "$T" | head -1)"
if [ "$HAVE_PPE" != "$WANT_PPE" ]; then
  perl -0pi -e "s/^(ppe = \\{ version = \")[^\"]*(\", package = \"praxis-policy\")/\${1}$WANT_PPE\${2}/m" "$T"
  perl -0pi -e 's/\n\[patch\.crates-io\]\npraxis-policy = \{ git[^\n]*\n//' "$T"
  grep -q "^ppe = { version = \"$WANT_PPE\"" "$T" || { echo "ppe pin edit did not apply" >&2; exit 1; }
  APPLIED="$APPLIED ppe-pin($HAVE_PPE->$WANT_PPE,drop-git-patch)"
else PASSED="$PASSED ppe-pin"; fi
if ! grep -q '^praxis-filter = .*policy-builtins' "$T"; then
  perl -0pi -e 's/(\npraxis-filter = \{[^\n]*features = \["basic-auth-filter")\]/$1, "policy-builtins"]/' "$T"
  grep -q '^praxis-filter = .*policy-builtins' "$T" || { echo "policy-builtins edit did not apply" >&2; exit 1; }
  APPLIED="$APPLIED policy-builtins"
else PASSED="$PASSED policy-builtins"; fi
( cd "$B/praxis-ai" && cargo update -p praxis-proxy-core --precise "$PRAXIS_REV" >/dev/null ) || { echo "cargo update --precise $PRAXIS_REV failed:" >&2; ( cd "$B/praxis-ai" && cargo update -p praxis-proxy-core --precise "$PRAXIS_REV" 2>&1 | tail -5 >&2 ); exit 1; }
APPLIED="$APPLIED lock(praxis@${PRAXIS_REV:0:8})"
PPE_RES="$(cd "$B/praxis-ai" && cargo tree -i praxis-policy --depth 0 2>/dev/null | head -1)"
[ "$(cd "$B/praxis-ai" && cargo tree -i praxis-policy 2>/dev/null | grep -c '^praxis-policy ')" = 1 ] || { echo "more than one praxis-policy in the graph" >&2; exit 1; }

echo "[build] praxis-ai ${AI_REV:0:8}, praxis ${PRAXIS_REV:0:8}, $PPE_RES; applied:${APPLIED:- none}; passed-on:${PASSED:- none}; features=$FEATURES"
cp "$DEMO_DIR/gateway/Containerfile" "$B/Containerfile"
TAG="dev-$(date +%s)"
DNS_ARGS=()
if [ -n "${BUILD_DNS:-}" ]; then DNS_ARGS=(--dns "$BUILD_DNS")
elif ! podman run --rm docker.io/library/alpine:3.24 wget -q -T 8 -O /dev/null https://static.rust-lang.org/ >/dev/null 2>&1; then
  echo "[build] container DNS cannot resolve static.rust-lang.org; building with --dns 1.1.1.1 (set BUILD_DNS to override)"; DNS_ARGS=(--dns 1.1.1.1)
fi
START=$(date +%s)
podman build ${DNS_ARGS[@]+"${DNS_ARGS[@]}"} -f "$B/Containerfile" \
  --build-arg "GATEWAY_FEATURES=$FEATURES" --build-arg "GATEWAY_PROFILE=$PROFILE" \
  --label "maas.praxis-ai=${AI_REV:0:8}" --label "maas.praxis=${PRAXIS_REV:0:8}" --label "maas.ppe=$PPE_RES" --label "maas.features=$FEATURES" \
  -t "localhost/$IMAGE_NAME:$TAG" "$B"
printf 'image=localhost/%s:%s\nflavor=praxis-ai\npraxis-ai=%s\npraxis=%s\nppe=%s\nfeatures=%s\nprofile=%s\npatches_applied=%s\npatches_passed_on=%s\nbuild_seconds=%s\n' \
  "$IMAGE_NAME" "$TAG" "$AI_REV" "$PRAXIS_REV" "$PPE_RES" "$FEATURES" "$PROFILE" "${APPLIED:-none}" "${PASSED:-none}" "$(( $(date +%s) - START ))" > "$BUILD/.build-info-$IMAGE_NAME"
if [ "${NO_LOAD:-0}" != 1 ]; then
  podman save -o "$BUILD/$IMAGE_NAME.tar" "localhost/$IMAGE_NAME:$TAG"
  command kind load image-archive "$BUILD/$IMAGE_NAME.tar" --name "$CLUSTER"; rm -f "$BUILD/$IMAGE_NAME.tar"
fi
echo "$TAG" > "$BUILD/.last-tag-$IMAGE_NAME"
echo "[build] done: localhost/$IMAGE_NAME:$TAG"
