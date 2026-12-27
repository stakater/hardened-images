#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself): the
# ClusterRoleBinding that lets OpenBao's service account review tokens. By
# name, so only this run's.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
kubectl delete clusterrolebinding "openbao-snapshot-agent-$NS" --ignore-not-found >/dev/null 2>&1
exit 0
