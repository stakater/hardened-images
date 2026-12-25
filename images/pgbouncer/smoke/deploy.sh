#!/usr/bin/env bash
# Deploy PgBouncer for the smoke test (scripts/smoke-test.sh).
#
# PgBouncer serves PostgreSQL's protocol, not HTTP, and is nothing without a
# server behind it. So this starts two pods under restricted pod security with
# a read-only root filesystem and no route to the internet: our published
# PostgreSQL (FACTORY_POSTGRESQL_IMAGE, a fixture) behind the Service
# "backend", and the image under test in front of it, behind the Service
# "pgbouncer". Both ask for a SCRAM password, over the network. Passes when
# both are Ready and a query through PgBouncer is answered. What PgBouncer
# does is the functional test's job. Everything is in the namespace, so there
# is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
BACKEND=${FACTORY_POSTGRESQL_IMAGE:?FACTORY_POSTGRESQL_IMAGE must be set (test-pins.env)}

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
init_list=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)

# PostgreSQL needs a passwd entry for an arbitrary UID: nss_wrapper, in the
# image for this, gives it one (scripts/functional-lib.sh, postgres_pod).
# shellcheck disable=SC2016 # expanded by the pod's shell, not this one
start='set -e
echo "postgres:x:$(id -u):0:PostgreSQL:/data:/bin/bash" >/tmp/passwd
export NSS_WRAPPER_PASSWD=/tmp/passwd NSS_WRAPPER_GROUP=/etc/group LD_PRELOAD=libnss_wrapper.so
initdb -D /data/pgdata -U postgres --auth-local=trust --auth-host=scram-sha-256 >/dev/null
echo "host all all all scram-sha-256" >>/data/pgdata/pg_hba.conf
echo "create role app login password '"'stack-test-only'"'" | postgres --single -D /data/pgdata postgres >/dev/null
exec postgres -D /data/pgdata -c listen_addresses="*" -c unix_socket_directories=/tmp'

# Two server connections at most, shared by transaction, so the functional
# test can tell pooling from passing connections through.
ini='[databases]
app = host=backend port=5432 dbname=postgres
[pgbouncer]
listen_addr = 0.0.0.0
listen_port = 6432
unix_socket_dir =
auth_type = scram-sha-256
auth_file = /etc/pgbouncer/userlist.txt
admin_users = admin
pool_mode = transaction
default_pool_size = 2
'
users='"app" "stack-test-only"
"admin" "stack-test-only-admin"
'

jq -n --arg image "$IMAGE" --arg backend "$BACKEND" --arg start "$start" --arg ini "$ini" --arg users "$users" \
  --arg uid "${TEST_RUN_AS_USER:-}" --argjson init "$init_list" '
  def pod($name; $container; $volumes): {
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $name, labels: { "stakater.com/functional": $name, "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, enableServiceLinks: false, terminationGracePeriodSeconds: 5,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)),
      initContainers: $init, volumes: $volumes,
      containers: [ $container + { name: $name, imagePullPolicy: "IfNotPresent",
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } } ]
    } };
  def service($name; $port): { apiVersion: "v1", kind: "Service", metadata: { name: $name },
    spec: { selector: { "stakater.com/functional": $name }, ports: [ { port: $port } ] } };
  { apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Secret", metadata: { name: "pgbouncer" }, stringData: { "pgbouncer.ini": $ini, "userlist.txt": $users } },
    service("backend"; 5432),
    service("pgbouncer"; 6432),
    pod("backend"; { image: $backend, command: [ "/bin/bash", "-c", $start ],
        volumeMounts: [ { name: "data", mountPath: "/data" }, { name: "tmp", mountPath: "/tmp" } ],
        readinessProbe: { exec: { command: [ "pg_isready", "-h", "/tmp", "-U", "postgres" ] }, periodSeconds: 2, failureThreshold: 90 } };
      [ { name: "data", emptyDir: {} }, { name: "tmp", emptyDir: {} } ]),
    pod("pgbouncer"; { image: $image, args: [ "/etc/pgbouncer/pgbouncer.ini" ],
        volumeMounts: [ { name: "config", mountPath: "/etc/pgbouncer", readOnly: true } ],
        readinessProbe: { tcpSocket: { port: 6432 }, periodSeconds: 2, failureThreshold: 60 } };
      [ { name: "config", secret: { secretName: "pgbouncer" } } ])
  ] }' | kubectl -n "$NS" apply -f - >/dev/null

if ! kubectl -n "$NS" wait --for=condition=Ready pod/backend pod/pgbouncer --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
  echo "deploy: PostgreSQL or PgBouncer did not become ready" >&2
  for p in backend pgbouncer; do
    echo "--- $p" >&2
    kubectl -n "$NS" logs "$p" --all-containers --tail=20 >&2 || true
  done
  exit 1
fi
restarts=$(kubectl -n "$NS" get pod pgbouncer -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: PgBouncer restarted ($restarts)" >&2
  exit 1
}
got=$(kubectl -n "$NS" exec backend -c backend -- env PGPASSWORD=stack-test-only PGCONNECT_TIMEOUT=10 \
  psql -X -h pgbouncer -p 6432 -U app -d app -tAc 'select current_user') || true
[ "$got" = app ] || {
  echo "deploy: a query through PgBouncer answered '$got', not app" >&2
  kubectl -n "$NS" logs pgbouncer --all-containers --tail=20 >&2 || true
  exit 1
}
echo "ok   - PgBouncer is up in front of PostgreSQL and answers a query (UID ${TEST_RUN_AS_USER:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
