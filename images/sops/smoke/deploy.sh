#!/usr/bin/env bash
# Deploy sops for the smoke test (scripts/smoke-test.sh).
#
# sops serves nothing, so it cannot be probed over HTTP. This runs it the way
# a CI job does, as a pod under restricted pod security (an arbitrary UID in
# group 0, read-only root filesystem, no capabilities, no route to the
# internet) with an emptyDir on /tmp, its HOME. The pod waits; it is Ready
# only once sops, run from inside it, prints its version without asking the
# internet for a newer one. functional/test.sh then encrypts and decrypts in
# it.
# Passes when the pod is Ready and has not restarted. Everything it makes is in
# the namespace, so there is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done

jq -n --arg image "$IMAGE" --arg uid "$uid" --argjson init "$init_list" '{
  apiVersion: "v1", kind: "Pod",
  metadata: { name: "sops", labels: { "app.kubernetes.io/name": "sops", "stakater.com/no-internet": "true" } },
  spec: {
    restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 5,
    securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
      + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)),
    initContainers: $init,
    volumes: [ { name: "tmp", emptyDir: {} } ],
    containers: [ {
      name: "sops", image: $image, imagePullPolicy: "IfNotPresent",
      command: [ "/bin/bash", "-c", "trap \"exit 0\" TERM; while :; do sleep 1; done" ],
      volumeMounts: [ { name: "tmp", mountPath: "/tmp" } ],
      securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
      readinessProbe: { exec: { command: [ "sops", "--version", "--disable-version-check" ] },
                        periodSeconds: 3, timeoutSeconds: 10, failureThreshold: 60 }
    } ]
  } }' | kubectl -n "$NS" apply -f - >/dev/null

if ! kubectl -n "$NS" wait --for=condition=Ready pod/sops --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
  echo "deploy: the sops pod did not become ready within $((TIMEOUT * 2))s" >&2
  kubectl -n "$NS" describe pod sops | tail -15 >&2 || true
  kubectl -n "$NS" logs sops --all-containers --tail=15 >&2 || true
  exit 1
fi
restarts=$(kubectl -n "$NS" get pod sops -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the sops pod restarted ($restarts)" >&2
  exit 1
}
echo "ok   - sops answers from inside its pod (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
