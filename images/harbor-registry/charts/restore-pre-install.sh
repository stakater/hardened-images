#!/usr/bin/env bash
# What charts/harbor needs in the harbor-restore scenario: the harbor-ha setup
# (charts/harbor-config/tests/chart-test/ha.sh), for release ct-harbor-restore.
exec "$(dirname "$0")/../../../charts/harbor-config/tests/chart-test/ha.sh"
