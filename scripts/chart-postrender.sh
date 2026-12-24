#!/usr/bin/env bash
# Helm post-renderer for the chart test (story T.3, scripts/chart-deploy.sh):
# every pod the chart makes gets what the smoke test gives its own pods:
#   - the label stakater.com/no-internet, so the namespace's no-internet
#     network policy takes hold of it;
#   - the init container TEST_NO_INTERNET_INIT (JSON), which holds the pod
#     back until that policy has taken hold;
#   - with TEST_RUN_AS_USER set (kind), that UID in group 0 AND that fsGroup, as
#     OpenShift's restricted-v2 assigns all three; unset (OpenShift), the
#     cluster's own. fsGroup matters as much as the UID: a secret volume is
#     owned by root and charts commonly mount it 0400, and the kubelet only adds
#     group read when fsGroup is set. Without it a pod that may not run as root
#     cannot read its own credentials - it starts, fails, and the install simply
#     times out with nothing to say why (seen with charts/valkey, 2026-12-21).
# Manifests come on stdin and go to stdout, as Helm passes them.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

# Where each kind keeps its pod template.
templates='(select(.kind == "Pod") | .),
  (select(.kind == "Deployment" or .kind == "StatefulSet" or .kind == "DaemonSet" or .kind == "ReplicaSet" or .kind == "Job") | .spec.template),
  (select(.kind == "CronJob") | .spec.jobTemplate.spec.template)'
expr="($templates).metadata.labels.\"stakater.com/no-internet\" = \"true\""
if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then
  expr="$expr | ($templates).spec.initContainers |= [env(TEST_NO_INTERNET_INIT)] + (. // [])"
fi
if [ -n "${TEST_RUN_AS_USER:-}" ]; then
  expr="$expr | ($templates).spec.securityContext.runAsUser = env(TEST_RUN_AS_USER) | ($templates).spec.securityContext.runAsGroup = 0 | ($templates).spec.securityContext.fsGroup = env(TEST_RUN_AS_USER)"
fi
"$ENGINE" run --rm -i -e TEST_NO_INTERNET_INIT -e TEST_RUN_AS_USER "$YQ_IMAGE" "$expr"
