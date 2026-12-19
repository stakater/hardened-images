#!/usr/bin/env bash
# Deploy the AWS KMS plugin for the smoke test (scripts/smoke-test.sh).
#
# The image serves nothing and the plugin cannot run alone: it is an init
# container that copies the plugin into OpenBao's plugin volume. So this runs
# it that way, as SCO's chart does: one pod under restricted pod security (an
# arbitrary UID in group 0, read-only root filesystem, no capabilities, no
# route to the internet), with this image as an init container that writes
# /openbao/plugins, an emptyDir, using its own entrypoint and arguments, and
# our OpenBao (OPENBAO_IMAGE in tools.env) as the container, in development
# mode. The pod is Ready once OpenBao's container sees an executable plugin
# there. Passes when the init container exited 0 and the pod is Ready and has
# not restarted. Whether OpenBao then starts the plugin is the functional
# test's job. Everything it makes is in the namespace, so there is no
# cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
OPENBAO=${OPENBAO_IMAGE:?OPENBAO_IMAGE must be set (tools.env): the OpenBao the plugin is copied for}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)
POD=kms-aws

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done

jq -n --arg image "$IMAGE" --arg openbao "$OPENBAO" --arg uid "$uid" --arg pod "$POD" --argjson init "$init_list" '
  { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } as $restricted
  | {
  apiVersion: "v1", kind: "Pod",
  metadata: { name: $pod, labels: { "app.kubernetes.io/name": $pod, "stakater.com/no-internet": "true" } },
  spec: {
    restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 5,
    securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
      + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
    volumes: [ { name: "plugins", emptyDir: {} } ],
    initContainers: ($init + [ {
      name: "plugin", image: $image, imagePullPolicy: "IfNotPresent",
      volumeMounts: [ { name: "plugins", mountPath: "/openbao/plugins" } ],
      securityContext: $restricted
    } ]),
    containers: [ {
      name: "openbao", image: $openbao, imagePullPolicy: "IfNotPresent",
      args: [ "server", "-dev", "-dev-no-store-token", "-dev-listen-address=127.0.0.1:8200" ],
      volumeMounts: [ { name: "plugins", mountPath: "/openbao/plugins", readOnly: true } ],
      securityContext: $restricted,
      readinessProbe: { exec: { command: [ "/bin/sh", "-c", "test -x /openbao/plugins/openbao-plugin-kms-aws" ] },
                        periodSeconds: 2, failureThreshold: 60 }
    } ]
  } }' | kubectl -n "$NS" apply -f - >/dev/null

if ! kubectl -n "$NS" wait --for=condition=Ready "pod/$POD" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
  echo "deploy: the pod did not become ready within $((TIMEOUT * 2))s: no executable plugin in /openbao/plugins" >&2
  kubectl -n "$NS" describe pod "$POD" | tail -15 >&2 || true
  kubectl -n "$NS" logs "$POD" --all-containers --tail=15 >&2 || true
  exit 1
fi
copied=$(kubectl -n "$NS" get pod "$POD" -o json | jq -r '.status.initContainerStatuses[] | select(.name == "plugin") | .state.terminated.exitCode // "none"')
[ "$copied" = "0" ] || {
  echo "deploy: the plugin's init container did not exit 0 (exit code: $copied)" >&2
  exit 1
}
restarts=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the pod restarted ($restarts)" >&2
  exit 1
}
echo "ok   - as an init container, the image copied the plugin into OpenBao's plugin volume (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
