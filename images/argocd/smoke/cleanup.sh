#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself):
# Argo CD's three CRDs, only if this run installed them (delete_run_objects,
# ADR-007 rev 6 rule 1). Nothing else of Argo CD's is cluster-scoped: the
# namespaced install has Roles only. The test's Applications carry no
# finalizer, so the CRDs do not wait for a controller that is gone.
set -uo pipefail

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

delete_run_objects customresourcedefinitions '\.argoproj\.io$'
