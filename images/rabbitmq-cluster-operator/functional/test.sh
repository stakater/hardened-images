#!/usr/bin/env bash
# Functional test for rabbitmq-cluster-operator (ADR-010). The cases are in
# test.bats, run with bats (scripts/bats.sh).
exec "$(dirname "$0")/../../../scripts/bats.sh" "$(dirname "$0")/test.bats"
