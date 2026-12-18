#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# A model served in-cluster needs no key. The route allows that explicitly, and
# the caller's credentials are removed all the same.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "Bob asks for granite-local, sending his API key and an x-api-key"
fresh_gateway
call bob granite-local -H "x-api-key: sk-caller-supplied"
expect_status 200
expect_calls "$LOCAL" "local model" 1
expect_json "no Authorization reached it" false "$LOCAL/_requests" '.[0].authorization'
expect_json "no x-api-key reached it" false "$LOCAL/_requests" '.[0].x_api_key'

finish
