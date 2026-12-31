#!/usr/bin/env bash
# Functional test for Harbor's Trivy adapter (ADR-010). The cases are in
# test.bats, run with bats (story T.2's harness, SA-9844).
exec "$(dirname "$0")/../../../scripts/bats.sh" "$(dirname "$0")/test.bats"
