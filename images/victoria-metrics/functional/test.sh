#!/usr/bin/env bash
# Functional test for VictoriaMetrics (single node) (ADR-010). The cases are in
# test.bats, run with bats.
exec "$(dirname "$0")/../../../scripts/bats.sh" "$(dirname "$0")/test.bats"
