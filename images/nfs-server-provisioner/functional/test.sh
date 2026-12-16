#!/usr/bin/env bash
# Functional test for the NFS server provisioner (ADR-010, story G.1).
# The cases are in test.bats, run with bats (story T.2).
exec "$(dirname "$0")/../../../scripts/bats.sh" "$(dirname "$0")/test.bats"
