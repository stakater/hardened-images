#!/usr/bin/env bash
# Remove what scripts/xpkg-smoke.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself):
# the package, its runtime config and any helper function, while Crossplane
# still runs to release their finalizers, then Crossplane, then Crossplane's
# own CRDs and webhook configuration, but only if this test's Crossplane
# installed them (crossplane_claim, lib.sh): the OpenShift cluster outlives
# the test.
#
# A package's dependencies (story X.2) go first, while Crossplane still runs:
# what the test made of their kinds, the package under test, then each
# dependency (labelled stakater.com/xpkg-smoke=dependency) and its runtime
# config, then the ImageConfig xpkg-smoke-mirror.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
if kubectl -n "$NS" get configmap "$CROSSPLANE_OWNER" >/dev/null 2>&1; then
  crossplane_delete_resources "$NS" 20 force
  case "${TEST_PACKAGE_TYPE:-}" in
    provider | function)
      [ -z "${TEST_NAME:-}" ] ||
        kubectl delete "$TEST_PACKAGE_TYPE.pkg.crossplane.io" "$TEST_NAME" --ignore-not-found --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1
      ;;
  esac
  kubectl delete providers.pkg.crossplane.io,functions.pkg.crossplane.io -l stakater.com/xpkg-smoke=dependency \
    --ignore-not-found --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1
  kubectl delete deploymentruntimeconfigs.pkg.crossplane.io -l stakater.com/xpkg-smoke=dependency \
    --ignore-not-found --timeout="${TIMEOUT}s" >/dev/null 2>&1
  kubectl delete imageconfigs.pkg.crossplane.io xpkg-smoke-mirror --ignore-not-found --timeout="${TIMEOUT}s" >/dev/null 2>&1
fi
crossplane_remove "$NS" xpkg-smoke-crossplane "$TIMEOUT"
