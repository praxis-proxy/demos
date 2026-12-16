#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Copyright (c) 2026 Praxis Contributors

# The password file is replaced with one that cannot load (an MD5 `$apr1$`
# hash, which the gateway refuses). It keeps serving the last good copy for
# max_staleness_secs (6s), then refuses everyone rather than guess.
set -euo pipefail
source "$(dirname "$0")/_lib.sh"

step "The password file is replaced with one in a refused scheme"
fresh_gateway
call /step1/ alice "$ALICE"
expect_status 200
printf 'alice:$apr1$demo$Ik3wBxmJ0l1Ff0iTqTQ0v/\n' | edit_working_copy htpasswd

step "Past the 2s reload interval, the last good copy still serves"
sleep 3
call /step1/ alice "$ALICE"
expect_status 200

step "Past the 6s staleness limit, every request is refused"
poll_until_status 401 6 /step1/ alice "$ALICE"
expect_status 401
expect_violation auth.directory_unavailable

finish
