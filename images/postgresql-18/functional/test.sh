#!/usr/bin/env bash
# Functional test for PostgreSQL with pgvector and pgaudit (ADR-010, story D.2).
# The cases are in test.bats, run with bats (story T.2).
exec "$(dirname "$0")/../../../scripts/bats.sh" "$(dirname "$0")/test.bats"
