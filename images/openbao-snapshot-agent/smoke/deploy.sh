#!/usr/bin/env bash
# Deploy openbao-snapshot-agent for the smoke test (scripts/smoke-test.sh).
#
# The agent serves nothing: it runs once, as a CronJob's job does, takes a raft
# snapshot of OpenBao and uploads it to S3. So this runs, in the test
# namespace and under restricted pod security (an arbitrary UID in group 0,
# read-only root filesystem, no capabilities, no route to the internet):
#   - our own OpenBao (OPENBAO_IMAGE in tools.env), a real server with raft
#     storage on an empty volume, initialised and unsealed here with one key,
#     behind the Service "openbao". Kubernetes auth is enabled at
#     auth/kubernetes and checks tokens with the cluster's TokenReview API,
#     as OpenBao's service account "openbao" (bound to system:auth-delegator
#     by the one cluster-scoped object this makes, removed by cleanup.sh).
#     The role "snapshot" lets the service account "snapshot" of this
#     namespace read sys/storage/raft/snapshot, and nothing else; the role
#     "other" is bound to a service account that does not exist (the
#     functional test's control). The key and the root token never leave
#     the OpenBao pod: one exec does all of it;
#   - our own SeaweedFS (SEAWEEDFS_IMAGE in tools.env), weed mini, serving S3
#     behind the Service "seaweedfs", as images/rclone tests against it. The
#     credentials are made up for this test;
#   - the image under test, as the pod "agent", with the service account
#     "snapshot", upstream's environment variables (OpenBao's address, the
#     auth path and role, the S3 host and its credentials, s3cmd's --no-ssl)
#     and an empty /bao-snapshots, as upstream's cronjob gives it. It waits;
#     it is Ready once bao and rclone in it answer. The functional test runs
#     /bao-snapshot.sh in it.
# Passes when the three pods are Ready and none has restarted.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
OPENBAO=${OPENBAO_IMAGE:?OPENBAO_IMAGE must be set (tools.env): the OpenBao the agent takes a snapshot of}
SEAWEEDFS=${SEAWEEDFS_IMAGE:?SEAWEEDFS_IMAGE must be set (tools.env): the S3 endpoint the agent uploads to}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)
# The one cluster-scoped object (cleanup.sh removes it by this name).
BINDING=openbao-snapshot-agent-$NS

# The S3 credentials SeaweedFS accepts and the agent uses: the test's only.
KEY=functional-test
SECRET=functional-test-only-secret

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done

# pod <name> <image> <service account or ""> <container json fragment> <mount
# paths json> [extra volumes json]: a bare pod under restricted pod security,
# with no route to the internet and an empty volume on each path given. A
# service account given is mounted (its token is what is tested); none, none.
pod() {
  jq -n --arg name "$1" --arg image "$2" --arg sa "$3" --argjson extra "$4" --argjson mounts "$5" \
    --argjson vols "${6:-[]}" --arg uid "$uid" --argjson init "$init_list" '{
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $name, labels: { "app.kubernetes.io/name": $name, "stakater.com/no-internet": "true" } },
    spec: ({
      restartPolicy: "Never", automountServiceAccountToken: ($sa != ""), terminationGracePeriodSeconds: 5,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)),
      initContainers: $init,
      volumes: ([ $mounts | to_entries[] | { name: "v\(.key)", emptyDir: {} } ] + [ $vols[] | .volume ]),
      containers: [ ({
        name: $name, image: $image, imagePullPolicy: "IfNotPresent",
        volumeMounts: ([ $mounts | to_entries[] | { name: "v\(.key)", mountPath: .value } ] + [ $vols[] | .mount ]),
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
      } + $extra) ]
    } + (if $sa == "" then {} else { serviceAccountName: $sa } end)) }'
}

ready() { # <pod> <what it waits for>
  kubectl -n "$NS" wait --for=condition=Ready "pod/$1" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 && return 0
  echo "deploy: $2 within $((TIMEOUT * 2))s" >&2
  kubectl -n "$NS" describe pod "$1" | tail -15 >&2 || true
  kubectl -n "$NS" logs "$1" --all-containers --tail=15 >&2 || true
  exit 1
}

# OpenBao: its service accounts, the reviewer binding, its configuration, the
# server and its Service. A fixture, not the image under test.
{
  jq -n --arg ns "$NS" --arg binding "$BINDING" '
    { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: "openbao", namespace: $ns } },
    { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: "snapshot", namespace: $ns } },
    { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding", metadata: { name: $binding },
      roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: "system:auth-delegator" },
      subjects: [ { kind: "ServiceAccount", name: "openbao", namespace: $ns } ] },
    { apiVersion: "v1", kind: "ConfigMap", metadata: { name: "openbao", namespace: $ns },
      data: { "config.hcl": "disable_mlock = true\nlistener \"tcp\" {\n  address     = \"0.0.0.0:8200\"\n  tls_disable = 1\n}\nstorage \"raft\" {\n  path    = \"/openbao/data\"\n  node_id = \"openbao-0\"\n}\napi_addr     = \"http://127.0.0.1:8200\"\ncluster_addr = \"http://127.0.0.1:8201\"\n" } },
    { apiVersion: "v1", kind: "Service", metadata: { name: "openbao", namespace: $ns },
      spec: { selector: { "app.kubernetes.io/name": "openbao" }, ports: [ { port: 8200, targetPort: 8200 } ] } }'
  pod openbao "$OPENBAO" openbao "$(jq -n '{
    args: [ "server", "-config=/openbao/config/config.hcl" ],
    env: [ { name: "BAO_ADDR", value: "http://127.0.0.1:8200" }, { name: "HOME", value: "/tmp" } ],
    ports: [ { containerPort: 8200 } ],
    readinessProbe: { httpGet: { path: "/v1/sys/health?uninitcode=200&sealedcode=200&standbycode=200", port: 8200 },
                      periodSeconds: 2, failureThreshold: 60 } }')" '["/openbao/data", "/tmp"]' \
    '[{ "volume": { "name": "config", "configMap": { "name": "openbao" } }, "mount": { "name": "config", "mountPath": "/openbao/config", "readOnly": true } }]'
} | jq -s '{ apiVersion: "v1", kind: "List", items: . }' | kubectl -n "$NS" apply -f - >/dev/null
ready openbao "OpenBao did not start"

# Initialise, unseal, and configure Kubernetes auth, in one exec: the unseal
# key and the root token stay in the pod's shell and are never printed.
# shellcheck disable=SC2016 # expanded inside the pod, not here
setup='set -eu
out=$(bao operator init -key-shares=1 -key-threshold=1)
key=$(printf "%s\n" "$out" | sed -n "s/^Unseal Key 1: //p")
BAO_TOKEN=$(printf "%s\n" "$out" | sed -n "s/^Initial Root Token: //p")
export BAO_TOKEN
[ -n "$key" ] && [ -n "$BAO_TOKEN" ] || { echo "no unseal key or root token in the init output" >&2; exit 1; }
bao operator unseal "$key" >/dev/null
i=0
until bao read -field=leader_address sys/leader >/dev/null 2>&1 && [ "$(bao read -field=is_self sys/leader)" = true ]; do
  i=$((i + 1)); [ "$i" -lt 60 ] || { echo "raft did not elect this node leader" >&2; exit 1; }; sleep 1
done
bao auth enable kubernetes >/dev/null
bao write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc >/dev/null
printf "path \"sys/storage/raft/snapshot\" {\n  capabilities = [\"read\"]\n}\n" | bao policy write snapshot - >/dev/null
bao write auth/kubernetes/role/snapshot bound_service_account_names=snapshot \
  bound_service_account_namespaces="$NS" policies=snapshot ttl=10m >/dev/null
bao write auth/kubernetes/role/other bound_service_account_names=someone-else \
  bound_service_account_namespaces="$NS" policies=snapshot ttl=10m >/dev/null
echo configured'
kubectl -n "$NS" exec openbao -- env NS="$NS" /bin/sh -c "$setup" | grep -qx configured || {
  echo "deploy: could not initialise, unseal and configure OpenBao" >&2
  kubectl -n "$NS" logs openbao --tail=15 >&2 || true
  exit 1
}

# SeaweedFS: weed mini, S3 on 8333. A fixture, not the image under test.
{
  pod seaweedfs "$SEAWEEDFS" "" "$(jq -n --arg key "$KEY" --arg secret "$SECRET" '{
    args: [ "mini", "-dir=/data" ],
    env: [ { name: "AWS_ACCESS_KEY_ID", value: $key }, { name: "AWS_SECRET_ACCESS_KEY", value: $secret } ],
    ports: [ { containerPort: 8333 } ],
    readinessProbe: { httpGet: { path: "/healthz", port: 8333 }, periodSeconds: 2, failureThreshold: 60 } }')" '["/data", "/tmp"]'
  jq -n '{ apiVersion: "v1", kind: "Service", metadata: { name: "seaweedfs" },
    spec: { selector: { "app.kubernetes.io/name": "seaweedfs" }, ports: [ { port: 8333, targetPort: 8333 } ] } }'
} | jq -s '{ apiVersion: "v1", kind: "List", items: . }' | kubectl -n "$NS" apply -f - >/dev/null
ready seaweedfs "SeaweedFS did not become ready"

# The agent: upstream's variables, as its kubernetes/cronjob.yaml sets them
# (S3_URI is set per run by the functional test). It waits; Ready once its
# bao and rclone answer.
# shellcheck disable=SC2016 # expanded inside the pod, not here
start='bao version >/dev/null && rclone version >/dev/null && touch /tmp/ready
trap "exit 0" TERM
while :; do sleep 1; done'
pod agent "$IMAGE" snapshot "$(jq -n --arg script "$start" --arg key "$KEY" --arg secret "$SECRET" '{
  command: [ "/bin/sh", "-c", $script ],
  env: [ { name: "BAO_ADDR", value: "http://openbao:8200" },
         { name: "BAO_AUTH_PATH", value: "kubernetes" },
         { name: "BAO_ROLE", value: "snapshot" },
         { name: "S3_HOST", value: "seaweedfs:8333" },
         { name: "S3_BUCKET", value: "seaweedfs:8333" },
         { name: "S3_URI", value: "s3://snapshots" },
         { name: "S3CMD_EXTRA_FLAG", value: "--no-ssl" },
         { name: "AWS_ACCESS_KEY_ID", value: $key },
         { name: "AWS_SECRET_ACCESS_KEY", value: $secret } ],
  readinessProbe: { exec: { command: [ "test", "-f", "/tmp/ready" ] }, periodSeconds: 2, failureThreshold: 60 } }')" \
  '["/bao-snapshots", "/tmp"]' | kubectl -n "$NS" apply -f - >/dev/null
ready agent "the agent's bao and rclone did not answer"

for p in openbao seaweedfs agent; do
  restarts=$(kubectl -n "$NS" get pod "$p" -o jsonpath='{.status.containerStatuses[0].restartCount}')
  [ "$restarts" = "0" ] || {
    echo "deploy: $p restarted ($restarts)" >&2
    exit 1
  }
done
echo "ok   - the agent runs next to our OpenBao (raft, unsealed, Kubernetes auth) and our SeaweedFS (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
