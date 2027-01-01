#!/usr/bin/env bash
# What charts/harbor needs in the harbor-ha scenario (story C.4 step 4):
# harbor-config and what it needs (charts/harbor-config/tests/chart-test/ha.sh).
exec "$(dirname "$0")/../../../charts/harbor-config/tests/chart-test/ha.sh"
