#!/usr/bin/env bash
# Sign an image by digest and attach the build's evidence to it:
#   scripts/sign-image.sh <repository@sha256:digest> <evidence-dir> [<test-result.json>...]
#
# The signature, then both SBOMs and the test result from <evidence-dir>, then
# each extra test result (the OpenShift run's). Every call goes through
# cosign-retry.sh. A release is tagged only after this succeeds (ADR-002
# rule 3, rev 17), so it runs on a digest and refuses anything else.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

REF=${1:?usage: sign-image.sh <repository@sha256:digest> <evidence-dir> [<test-result.json>...]}
EV=${2:?usage: sign-image.sh <repository@sha256:digest> <evidence-dir> [<test-result.json>...]}
shift 2

[[ "$REF" =~ @sha256:[a-f0-9]{64}$ ]] || {
  echo "sign-image: sign by digest only (name@sha256:...), got '$REF'" >&2
  exit 1
}
retry="$(dirname "$0")/cosign-retry.sh"
TEST_RESULT=https://in-toto.io/attestation/test-result/v0.1

"$retry" sign --yes "$REF"
"$retry" attest --yes --type spdxjson --predicate "$EV/sbom.image.spdx.json" "$REF"
"$retry" attest --yes --type spdxjson --predicate "$EV/sbom.deps.spdx.json" "$REF"
"$retry" attest --yes --type "$TEST_RESULT" --predicate "$EV/test-result.json" "$REF"
for extra in "$@"; do
  "$retry" attest --yes --type "$TEST_RESULT" --predicate "$extra" "$REF"
done
