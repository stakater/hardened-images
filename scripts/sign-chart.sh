#!/usr/bin/env bash
# Sign a chart by digest and attach its test result:
#   scripts/sign-chart.sh <repository@sha256:digest> <test-result.json>
#
# Story DS.6 (docs/planning/ds6-chart-publishing.md), ADR-012 rule 22 as rule 25
# amends it. The signature, then the test result (chart-test-result.sh), each
# through cosign-retry.sh. No SBOM: a chart holds templates, not packages; the
# images it names by digest carry their own. The chart is tagged only after
# this succeeds (ADR-002 rule 3), so it runs on a digest and refuses anything else.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

REF=${1:?usage: sign-chart.sh <repository@sha256:digest> <test-result.json>}
RESULT=${2:?usage: sign-chart.sh <repository@sha256:digest> <test-result.json>}

[[ "$REF" =~ @sha256:[a-f0-9]{64}$ ]] || {
  echo "sign-chart: sign by digest only (name@sha256:...), got '$REF'" >&2
  exit 1
}
jq -e '.result == "PASSED"' "$RESULT" >/dev/null 2>&1 || {
  echo "sign-chart: $RESULT is not a PASSED test result; nothing is signed" >&2
  exit 1
}
retry="$(dirname "$0")/cosign-retry.sh"
"$retry" sign --yes "$REF"
"$retry" attest --yes --type https://in-toto.io/attestation/test-result/v0.1 --predicate "$RESULT" "$REF"
