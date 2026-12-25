#!/usr/bin/env bash
# Deploy restic for the smoke test (scripts/smoke-test.sh).
#
# restic is a command line program: it serves nothing, so it cannot be probed
# over HTTP. This runs, in the test namespace and under restricted pod
# security (an arbitrary UID in group 0, read-only root filesystem, no
# capabilities, no route to the internet):
#   - our own SeaweedFS (SEAWEEDFS_IMAGE in tools.env), weed mini, serving S3
#     behind the Service "seaweedfs", its data and /tmp on empty volumes (as
#     images/seaweedfs runs it). The credentials are made up for this test;
#   - restic, as the pod "restic" that waits, with a writable /tmp (its HOME,
#     where it keeps its cache), and the S3 credentials in its environment.
# The restic pod's container first initialises a repository in a bucket of
# SeaweedFS's, through the image's entrypoint (upstream's /entrypoint.sh),
# then waits; it is Ready only once that repository answers. The functional
# test then backs up and restores through the same pod.
# Passes when both pods are Ready and neither has restarted. Everything it
# makes is in the namespace, so there is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
SEAWEEDFS=${SEAWEEDFS_IMAGE:?SEAWEEDFS_IMAGE must be set (tools.env): the S3 endpoint restic is tested against}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)

# The S3 credentials SeaweedFS accepts and restic uses: the test's only.
KEY=functional-test
SECRET=functional-test-only-secret

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done

# pod <name> <image> <container json fragment> <mount paths json>: a bare pod
# under restricted pod security, with no route to the internet and an empty
# volume on each path given.
pod() {
  jq -n --arg name "$1" --arg image "$2" --argjson extra "$3" --argjson mounts "$4" --arg uid "$uid" --argjson init "$init_list" '{
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $name, labels: { "app.kubernetes.io/name": $name, "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 5,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)),
      initContainers: $init,
      volumes: [ $mounts | to_entries[] | { name: "v\(.key)", emptyDir: {} } ],
      containers: [ ({
        name: $name, image: $image, imagePullPolicy: "IfNotPresent",
        volumeMounts: [ $mounts | to_entries[] | { name: "v\(.key)", mountPath: .value } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
      } + $extra) ]
    } }'
}

ready() { # <pod> <what it waits for>
  kubectl -n "$NS" wait --for=condition=Ready "pod/$1" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 && return 0
  echo "deploy: $2 within $((TIMEOUT * 2))s" >&2
  kubectl -n "$NS" describe pod "$1" | tail -15 >&2 || true
  kubectl -n "$NS" logs "$1" --all-containers --tail=15 >&2 || true
  exit 1
}

# SeaweedFS: weed mini, S3 on 8333. A fixture, not the image under test.
{
  pod seaweedfs "$SEAWEEDFS" "$(jq -n --arg key "$KEY" --arg secret "$SECRET" '{
    args: [ "mini", "-dir=/data" ],
    env: [ { name: "AWS_ACCESS_KEY_ID", value: $key }, { name: "AWS_SECRET_ACCESS_KEY", value: $secret } ],
    ports: [ { containerPort: 8333 } ],
    readinessProbe: { httpGet: { path: "/healthz", port: 8333 }, periodSeconds: 2, failureThreshold: 60 } }')" '["/data", "/tmp"]'
  jq -n '{ apiVersion: "v1", kind: "Service", metadata: { name: "seaweedfs" },
    spec: { selector: { "app.kubernetes.io/name": "seaweedfs" }, ports: [ { port: 8333, targetPort: 8333 } ] } }'
} | jq -s '{ apiVersion: "v1", kind: "List", items: . }' | kubectl -n "$NS" apply -f - >/dev/null
ready seaweedfs "SeaweedFS did not become ready"

# restic, through upstream's entrypoint: a repository in the bucket
# restic-smoke (restic makes the bucket), or the one an earlier deploy made in
# this namespace; then wait.
# shellcheck disable=SC2016 # expanded inside the pod, not here
start='until /entrypoint.sh cat config >/dev/null 2>&1 || /entrypoint.sh init; do sleep 2; done
touch /tmp/initialised
trap "exit 0" TERM
while :; do sleep 1; done'
pod restic "$IMAGE" "$(jq -n --arg script "$start" --arg key "$KEY" --arg secret "$SECRET" '{
  command: [ "/bin/bash", "-c", $script ],
  env: [ { name: "AWS_ACCESS_KEY_ID", value: $key }, { name: "AWS_SECRET_ACCESS_KEY", value: $secret },
         { name: "AWS_DEFAULT_REGION", value: "us-east-1" },
         { name: "RESTIC_REPOSITORY", value: "s3:http://seaweedfs:8333/restic-smoke" },
         { name: "RESTIC_PASSWORD", value: "smoke-test-only-password" } ],
  readinessProbe: { exec: { command: [ "test", "-f", "/tmp/initialised" ] }, periodSeconds: 2, failureThreshold: 60 } }')" '["/tmp"]' |
  kubectl -n "$NS" apply -f - >/dev/null
ready restic "restic did not initialise a repository on SeaweedFS"

for p in seaweedfs restic; do
  restarts=$(kubectl -n "$NS" get pod "$p" -o jsonpath='{.status.containerStatuses[0].restartCount}')
  [ "$restarts" = "0" ] || {
    echo "deploy: $p restarted ($restarts)" >&2
    exit 1
  }
done
echo "ok   - restic initialised a repository on a local SeaweedFS over S3 (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
