#!/usr/bin/env bash
# Remove what smoke/deploy.sh created outside the test namespace
# (scripts/smoke-test.sh runs this last; the namespace it deletes itself): the
# RabbitmqCluster CRD. The operator was namespace-scoped (a Role, no webhook),
# so nothing else is cluster-scoped. Only what this run created, by name
# (delete_run_objects, ADR-007 rev 6 rule 1): a cluster may run another
# RabbitMQ operator.
# The test namespace goes first, so the operator is gone and the finalizer it
# puts on a RabbitmqCluster has been taken off by the test (teardown_file)
# before the CRD goes.
set -uo pipefail
# errexit off: best-effort cleanup: every step runs even if an earlier one fails (check-scripts.sh, story Q.1)

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/../../../scripts/lib.sh"

delete_run_objects customresourcedefinitions '^customresourcedefinition\.apiextensions\.k8s\.io/rabbitmqclusters\.rabbitmq\.com$'
