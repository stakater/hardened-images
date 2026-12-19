#!/usr/bin/env bash
# Remove what scripts/xpkg-smoke.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself):
# the package, its runtime config and any helper function, while Crossplane
# still runs to release their finalizers, then Crossplane, then Crossplane's
# own CRDs and webhook configuration, but only if this test's Crossplane
# installed them (crossplane_claim, lib.sh): the OpenShift cluster outlives
# the test.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
crossplane_remove "$NS" xpkg-smoke-crossplane "${TEST_TIMEOUT:-90}"
