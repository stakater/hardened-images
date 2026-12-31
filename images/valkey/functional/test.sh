#!/usr/bin/env bash
# Functional test for Valkey with its JSON and search modules (ADR-010). The
# cases are in test.bats, run with bats (story T.2); in chart valkey too. In
# charts/redis (C.4 step 3a: the chart test sets CHART_NAME and names the
# release's pod in TEST_POD) the cases are that chart scenario's own,
# charts/redis/tests/functional/<scenario>.bats, where chart redis is scenario
# default and chart redis-<s> is scenario <s>, as for the Redis image.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR
here=$(cd "$(dirname "$0")" && pwd)
root="$here/../../.."
case ${TEST_POD:+chart}:${CHART_NAME:-} in
  chart:redis | chart:redis-*)
    scenario=default
    [ "$CHART_NAME" = redis ] || scenario=${CHART_NAME#redis-}
    file="$root/charts/redis/tests/functional/$scenario.bats"
    [ -f "$file" ] || {
      echo "functional: no test for chart scenario $scenario ($file)" >&2
      exit 1
    }
    exec "$root/scripts/bats.sh" "$file"
    ;;
esac
exec "$root/scripts/bats.sh" "$here/test.bats"
