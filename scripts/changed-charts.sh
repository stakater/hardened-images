#!/usr/bin/env bash
# The charts a merge publishes, as a JSON list:
#   scripts/changed-charts.sh <before-sha> <after-sha>
#
# Used by the workflow publish-charts.yaml (story DS.6,
# docs/planning/ds6-chart-publishing.md). A chart the factory writes that a
# person has made publishable (publish: in its ledger), whose chart/ changed or
# whose ledger gained publish:. An all-zero <before> lists every publishable
# chart. The definition is publishing_charts in change-kind-lib.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

BEFORE=${1:?usage: changed-charts.sh <before-sha> <after-sha>}
AFTER=${2:?usage: changed-charts.sh <before-sha> <after-sha>}
# A decision from a stale checkout is not CI's decision (story Q.1, gate 4).
# shellcheck source=scripts/freshness-lib.sh
. "$(dirname "$0")/freshness-lib.sh"
assert_fresh changed-charts.sh

# shellcheck source=scripts/change-kind-lib.sh
. "$(dirname "$0")/change-kind-lib.sh"
publishing_charts "$BEFORE" "$AFTER" | jq -R . | jq -cs .
