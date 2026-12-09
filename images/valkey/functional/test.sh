#!/usr/bin/env bash
# Functional test for Valkey with its JSON and search modules (ADR-010). The cases are in
# test.bats, run with bats (story T.2).
exec "$(dirname "$0")/../../../scripts/bats.sh" "$(dirname "$0")/test.bats"
