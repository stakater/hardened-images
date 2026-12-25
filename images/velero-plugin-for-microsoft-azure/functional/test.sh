#!/usr/bin/env bash
# Functional test for Velero's plugin for Microsoft Azure (ADR-010). The
# cases are in test.bats, run with bats (story T.2, SA-9844).
exec "$(dirname "$0")/../../../scripts/bats.sh" "$(dirname "$0")/test.bats"
