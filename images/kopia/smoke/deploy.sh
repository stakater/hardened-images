#!/usr/bin/env bash
# Deploy kopia for the smoke test (scripts/smoke-test.sh).
#
# kopia is a command line program that can also serve: kopia server start runs
# a repository server, with its web UI, for many clients. Its HTTP API and UI
# need a login and a connected repository, so a bare pod cannot be probed
# with smoke.port and smoke.path. This runs, in the test namespace and under
# restricted pod security (an arbitrary UID in group 0, read-only root
# filesystem, no capabilities, no route to the internet):
#   - our own SeaweedFS (SEAWEEDFS_IMAGE in tools.env), weed mini, serving S3
#     behind the Service "seaweedfs", its data and /tmp on empty volumes (as
#     images/seaweedfs runs it), with the bucket "kopia" made by weed shell
#     (kopia does not make buckets). The credentials are made up for this
#     test;
#   - kopia, as the pod "kopia" behind the Service "kopia", through the
#     image's entrypoint and with its own defaults (/app/config, /app/cache,
#     /app/logs on empty volumes, and /tmp, its HOME). Its container connects
#     to a repository in the bucket under the prefix smoke/ (or creates it,
#     the first time), adds the repository user smoke@client for the
#     functional test, then runs kopia server start over TLS, with a
#     certificate it makes, and HTTP basic auth. It is Ready only once the
#     server answers with the web UI, logged in.
# The functional test then works through the same pod.
# Passes when both pods are Ready and neither has restarted. Everything it
# makes is in the namespace, so there is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
SEAWEEDFS=${SEAWEEDFS_IMAGE:?SEAWEEDFS_IMAGE must be set (tools.env): the S3 endpoint kopia is tested against}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)

# The test's only credentials: S3 (SeaweedFS accepts them, kopia uses them),
# the repository's password, the server's basic auth, and the password of the
# repository user the functional test connects as. functional/test.bats uses
# the same values.
KEY=functional-test
SECRET=functional-test-only-secret
REPO_PASSWORD=smoke-test-only-password
SERVER_USER=smoke-admin
SERVER_PASSWORD=smoke-test-only-server-password
CLIENT_PASSWORD=smoke-test-only-client-password

ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
# shellcheck source=scripts/functional-lib.sh
. "$ROOT/scripts/functional-lib.sh"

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

service() { # <name> <port>
  jq -n --arg name "$1" --argjson port "$2" '{ apiVersion: "v1", kind: "Service", metadata: { name: $name },
    spec: { selector: { "app.kubernetes.io/name": $name }, ports: [ { port: $port, targetPort: $port } ] } }'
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
  service seaweedfs 8333
} | jq -s '{ apiVersion: "v1", kind: "List", items: . }' | kubectl -n "$NS" apply -f - >/dev/null
ready seaweedfs "SeaweedFS did not become ready"

# The bucket every repository of the test lives in, each under its own
# prefix. weed shell talks to the master weed mini runs in the same pod.
# Made, then listed: only the list decides (a second create fails).
# kubectl exec has no deadline of its own (SA-10582): bounded gives it one.
weed_shell() { # <command>
  bounded 30 kubectl -n "$NS" exec seaweedfs -c seaweedfs -- sh -c "echo '$1' | weed shell" </dev/null 2>&1
}
bucket() {
  weed_shell "s3.bucket.create -name kopia" >/dev/null || true
  grep -qw kopia <<<"$(weed_shell "s3.bucket.list")"
}
eventually "$TIMEOUT" bucket || {
  echo "deploy: could not make the bucket kopia in SeaweedFS: $(weed_shell s3.bucket.list | tail -3)" >&2
  exit 1
}

# kopia, through the image's entrypoint (/bin/kopia, found on PATH as kopia).
# shellcheck disable=SC2016 # expanded inside the pod, not here
start='s3="s3 --bucket=kopia --prefix=smoke/ --endpoint=seaweedfs:8333 --disable-tls"
until kopia repository connect $s3 >/dev/null 2>&1 || kopia repository create $s3; do sleep 2; done
kopia server user list | grep -qx "smoke@client" || kopia server user add smoke@client --user-password="$CLIENT_PASSWORD"
exec kopia server start --address=https://0.0.0.0:51515 --tls-generate-cert --tls-cert-file=/tmp/tls.crt --tls-key-file=/tmp/tls.key'
# shellcheck disable=SC2016 # expanded inside the pod, not here
probe='curl -fsSk -o /dev/null -u "$KOPIA_SERVER_USERNAME:$KOPIA_SERVER_PASSWORD" https://127.0.0.1:51515/'
{
  pod kopia "$IMAGE" "$(jq -n --arg script "$start" --arg probe "$probe" --arg key "$KEY" --arg secret "$SECRET" \
    --arg repo "$REPO_PASSWORD" --arg user "$SERVER_USER" --arg pass "$SERVER_PASSWORD" --arg client "$CLIENT_PASSWORD" '{
    command: [ "/bin/bash", "-c", $script ],
    env: [ { name: "AWS_ACCESS_KEY_ID", value: $key }, { name: "AWS_SECRET_ACCESS_KEY", value: $secret },
           { name: "KOPIA_PASSWORD", value: $repo },
           { name: "KOPIA_SERVER_USERNAME", value: $user }, { name: "KOPIA_SERVER_PASSWORD", value: $pass },
           { name: "CLIENT_PASSWORD", value: $client } ],
    ports: [ { containerPort: 51515 } ],
    readinessProbe: { exec: { command: [ "/bin/bash", "-c", $probe ] }, periodSeconds: 2, failureThreshold: 60 } }')" \
    '["/app/config", "/app/cache", "/app/logs", "/tmp"]'
  service kopia 51515
} | jq -s '{ apiVersion: "v1", kind: "List", items: . }' | kubectl -n "$NS" apply -f - >/dev/null
ready kopia "kopia did not serve its repository on SeaweedFS over TLS"

for p in seaweedfs kopia; do
  restarts=$(kubectl -n "$NS" get pod "$p" -o jsonpath='{.status.containerStatuses[0].restartCount}')
  [ "$restarts" = "0" ] || {
    echo "deploy: $p restarted ($restarts)" >&2
    exit 1
  }
done
echo "ok   - kopia serves a repository on a local SeaweedFS over S3, over TLS with its web UI (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
