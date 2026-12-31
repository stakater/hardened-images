#!/usr/bin/env bash
# Functional test for Harbor's Trivy adapter (ADR-010). The cases are in
# test.bats, run with bats (story T.2's harness, SA-9844). In the chart test
# of charts/harbor (CHART_NAME set, story C.4) the test is the Harbor images'
# shared one against the chart's install, which requires the core to report
# the adapter healthy.
if [ -n "${CHART_NAME:-}" ]; then
  exec "$(dirname "$0")/../../harbor-core/functional/test.sh"
fi
exec "$(dirname "$0")/../../../scripts/bats.sh" "$(dirname "$0")/test.bats"
