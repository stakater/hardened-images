#!/usr/bin/env bash
# What charts/harbor needs in the harbor-restore scenario: the harbor-ha setup
# (charts/harbor-config/tests/chart-test/ha.sh), for release ct-harbor-restore.
# One database instance: the scenario's point is the recovery from S3, and a
# recovery of three did not fit in the re-test's 1200 s on kind (PR #1059).
export HARBOR_DB_INSTANCES=1
# Nor harbor-config and its provider: the harbor-ha scenario tests them.
export HARBOR_NO_CONFIG=1
exec "$(dirname "$0")/../../../charts/harbor-config/tests/chart-test/ha.sh"
