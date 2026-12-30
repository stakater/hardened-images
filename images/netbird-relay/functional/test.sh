#!/usr/bin/env bash
# Functional test for the NetBird relay server (ADR-010, SA-11079). The cases are in
# test.bats, run with bats.
exec "$(dirname "$0")/../../../scripts/bats.sh" "$(dirname "$0")/test.bats"
