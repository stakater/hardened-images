#!/usr/bin/env bash
# Functional test for Redis (ADR-010). The image's own cases are in
# test.bats, run with bats (story T.2). In the chart test (story C.3: the
# chart test sets CHART_NAME and names the release's pod in TEST_POD) the
# cases are the chart scenario's: charts/redis/tests/functional/<scenario>.bats,
# where chart redis is scenario default and chart redis-<s> is scenario <s>.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR
here=$(cd "$(dirname "$0")" && pwd)
root="$here/../../.."
if [ -n "${TEST_POD:-}" ]; then
  chart=${CHART_NAME:?TEST_POD is set but CHART_NAME is not: which chart scenario is this?}
  scenario=default
  [ "$chart" = redis ] || scenario=${chart#redis-}
  file="$root/charts/redis/tests/functional/$scenario.bats"
  [ -f "$file" ] || {
    echo "functional: no test for chart scenario $scenario ($file)" >&2
    exit 1
  }
  exec "$root/scripts/bats.sh" "$file"
fi
exec "$root/scripts/bats.sh" "$here/test.bats"
