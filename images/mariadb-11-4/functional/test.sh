#!/usr/bin/env bash
# Functional test for MariaDB server (ADR-010, Jira SA-10538). The cases are
# in test.bats, run with bats (story T.2).
exec "$(dirname "$0")/../../../scripts/bats.sh" "$(dirname "$0")/test.bats"
