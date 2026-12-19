#!/usr/bin/env bash
# Deploy Keycloak for the smoke test (scripts/smoke-test.sh), against a
# PostgreSQL in the same namespace, as SCO runs it: production mode
# (kc.sh start), not development mode.
#
# Two pods, each with a Service, under restricted pod security:
#   - postgres: Red Hat's hardened PostgreSQL (POSTGRESQL_IMAGE, tools.env), a
#     fixture. Its entrypoint writes /etc/passwd for an arbitrary UID, so its
#     root filesystem stays writable; its data is an emptyDir.
#   - keycloak: the image under test, with a read-only root filesystem. It is
#     not pre-augmented (as upstream's and RHBK's images are not), so it builds
#     itself at start into /opt/keycloak/lib/quarkus: an init container from
#     the same image copies that directory into a writable volume first.
#     /opt/keycloak/data and /tmp are writable volumes too.
# The administrator's name and password are made up for this test; the
# functional test uses the same ones.
#
# Passes when Keycloak's management port reports ready (/health/ready, which
# includes the database) and it has not restarted.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
PG_IMAGE=${POSTGRESQL_IMAGE:?POSTGRESQL_IMAGE must be set (tools.env)}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
DB_PASSWORD=functional-only-db-password
ADMIN=functional-admin
ADMIN_PASSWORD=functional-only-password

pod_security() { # the pod-level security context, with the UID on kind only
  jq -n --arg uid "$uid" '{ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
    + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), fsGroup: 0 } end)'
}

jq -n --arg image "$PG_IMAGE" --arg password "$DB_PASSWORD" --argjson sec "$(pod_security)" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "Pod",
    metadata: { name: "postgres", labels: { "stakater.com/functional": "postgres" } },
    spec: {
      automountServiceAccountToken: false, securityContext: $sec,
      containers: [ {
        name: "postgres", image: $image,
        env: [ { name: "POSTGRES_USER", value: "keycloak" }, { name: "POSTGRES_DB", value: "keycloak" },
               { name: "POSTGRES_PASSWORD", value: $password },
               { name: "PGDATA", value: "/var/lib/postgresql/data/pgdata" } ],
        ports: [ { containerPort: 5432 } ],
        securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: ["ALL"] } },
        readinessProbe: { exec: { command: [ "pg_isready", "-U", "keycloak", "-d", "keycloak", "-h", "127.0.0.1" ] }, periodSeconds: 3, failureThreshold: 60 },
        volumeMounts: [ { name: "data", mountPath: "/var/lib/postgresql/data" } ]
      } ],
      volumes: [ { name: "data", emptyDir: {} } ]
    } },
  { apiVersion: "v1", kind: "Service", metadata: { name: "postgres" },
    spec: { selector: { "stakater.com/functional": "postgres" }, ports: [ { port: 5432 } ] } }
] }' | kubectl -n "$NS" apply -f - >/dev/null
kubectl -n "$NS" wait --for=condition=Ready pod/postgres --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
  echo "deploy: PostgreSQL (the fixture) did not become ready within $((TIMEOUT * 2))s" >&2
  kubectl -n "$NS" logs postgres --tail=20 >&2 || true
  exit 1
}
echo "ok   - PostgreSQL (fixture) is ready"

jq -n --arg image "$IMAGE" --arg dbpw "$DB_PASSWORD" --arg admin "$ADMIN" --arg adminpw "$ADMIN_PASSWORD" \
  --argjson sec "$(pod_security)" --argjson init "$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)" '
  { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } as $csec
  | { apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "Pod",
    metadata: { name: "keycloak", labels: { "stakater.com/functional": "keycloak", "stakater.com/no-internet": "true" } },
    spec: {
      automountServiceAccountToken: false, securityContext: $sec,
      initContainers: ($init + [ {
        name: "lib-quarkus", image: $image, command: [ "/bin/sh", "-c", "cp -R /opt/keycloak/lib/quarkus/. /work/" ],
        securityContext: $csec, volumeMounts: [ { name: "lib-quarkus", mountPath: "/work" } ]
      } ]),
      containers: [ {
        name: "keycloak", image: $image, imagePullPolicy: "IfNotPresent",
        args: [ "start", "--db=postgres", "--db-url-host=postgres", "--db-url-database=keycloak", "--db-username=keycloak",
                "--http-enabled=true", "--hostname-strict=false", "--health-enabled=true" ],
        env: [ { name: "KC_DB_PASSWORD", value: $dbpw },
               { name: "KC_BOOTSTRAP_ADMIN_USERNAME", value: $admin },
               { name: "KC_BOOTSTRAP_ADMIN_PASSWORD", value: $adminpw } ],
        ports: [ { containerPort: 8080 }, { containerPort: 9000 } ],
        securityContext: $csec,
        readinessProbe: { httpGet: { path: "/health/ready", port: 9000 }, periodSeconds: 5, failureThreshold: 120 },
        volumeMounts: [ { name: "data", mountPath: "/opt/keycloak/data" },
                        { name: "lib-quarkus", mountPath: "/opt/keycloak/lib/quarkus" },
                        { name: "tmp", mountPath: "/tmp" } ]
      } ],
      volumes: [ { name: "data", emptyDir: {} }, { name: "lib-quarkus", emptyDir: {} }, { name: "tmp", emptyDir: {} } ]
    } },
  { apiVersion: "v1", kind: "Service", metadata: { name: "keycloak" },
    spec: { selector: { "stakater.com/functional": "keycloak" }, ports: [ { name: "http", port: 8080 }, { name: "management", port: 9000 } ] } }
] }' | kubectl -n "$NS" apply -f - >/dev/null
echo "ok   - pods admitted under restricted pod security"

# Poll, so a container that exits is reported at once and not after the timeout.
deadline=$(($(date +%s) + TIMEOUT * 5))
while :; do
  ready=$(kubectl -n "$NS" get pod keycloak -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  restarts=$(kubectl -n "$NS" get pod keycloak -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  if [ "${restarts:-0}" != 0 ] || [ "$(date +%s)" -ge "$deadline" ]; then
    echo "deploy: Keycloak did not report ready on /health/ready within $((TIMEOUT * 5))s (restarts: ${restarts:-0})" >&2
    kubectl -n "$NS" logs keycloak --tail=30 >&2 || true
    exit 1
  fi
  sleep 3
done
echo "ok   - Keycloak is ready against PostgreSQL (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
