#!/usr/bin/env bash
# What charts/harbor needs from elsewhere, for the chart test (story C.4 step
# 3): run before the chart is installed, by each Harbor image's
# charts/pre-install.sh (scripts/chart-deploy.sh preInstall), in the test's
# namespace, under its restrictions (no route to the internet, the arbitrary
# UID). In production these are harbor-config's (step 4); here they are
# fixtures, our own images, never shipped:
#   - harbor-database: PostgreSQL 17 (HARBOR_POSTGRESQL_IMAGE), a database
#     "registry" owned by "harbor", password authentication over TCP; its
#     password generated here into the Secret harbor-database (key password);
#   - harbor-valkey: Valkey (VALKEY_IMAGE), no persistence, no password;
#   - harbor-s3: SeaweedFS's S3 gateway (SEAWEEDFS_IMAGE), the stand-in for
#     ODF's S3 (plan decision 3), with a bucket "harbor"; its keys generated
#     here into the Secret harbor-s3 (AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY,
#     an ObjectBucketClaim's names), the bucket made with the AWS CLI
#     (AWS_CLI_IMAGE).
# HARBOR_FIXTURES picks which (default "database valkey s3"; harbor-config's
# scenario, C.4 step 4, has its own database and cache and takes only s3), and
# HARBOR_BUCKETS the buckets made (default "harbor").
# A second run in the same namespace finds them there and changes nothing.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

ROOT=$(cd "$(dirname "$0")/../../../.." && pwd)
# shellcheck source=scripts/lib.sh
. "$ROOT/scripts/lib.sh"
# shellcheck source=scripts/functional-lib.sh
. "$ROOT/scripts/functional-lib.sh"
load_image_pins "$ROOT/images/harbor-core"

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
POSTGRES=${HARBOR_POSTGRESQL_IMAGE:?HARBOR_POSTGRESQL_IMAGE must be set (images/harbor-core/test-pins.env)}
VALKEY=${VALKEY_IMAGE:?VALKEY_IMAGE must be set (tools.env)}
SEAWEEDFS=${SEAWEEDFS_IMAGE:?SEAWEEDFS_IMAGE must be set (tools.env)}
AWS_CLI=${AWS_CLI_IMAGE:?AWS_CLI_IMAGE must be set (tools.env)}
FIXTURES=" ${HARBOR_FIXTURES:-database valkey s3} "
BUCKETS=${HARBOR_BUCKETS:-harbor}
want() { case "$FIXTURES" in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
uid=${TEST_RUN_AS_USER:-}
init_list=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)

die() {
  echo "harbor fixtures: $*" >&2
  exit 1
}
# secret <name> <key>=<value>...: made once; a second run keeps the first's.
secret() {
  local name=$1
  shift
  kubectl -n "$NS" get secret "$name" >/dev/null 2>&1 && return 0
  local args=()
  for kv in "$@"; do args+=(--from-literal="$kv"); done
  kubectl -n "$NS" create secret generic "$name" "${args[@]}" >/dev/null
}
secret_value() { kubectl -n "$NS" get secret "$1" -o "jsonpath={.data.$2}" | base64 -d; }
rand() { LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$1"; }

want database && secret harbor-database "password=$(rand 24)"
want s3 && secret harbor-s3 "AWS_ACCESS_KEY_ID=$(rand 20)" "AWS_SECRET_ACCESS_KEY=$(rand 40)"

pod_spec() { # <name> <image> <command json> <env json> <ports json> <probe json> <mounts json>
  jq -n --arg name "$1" --arg image "$2" --argjson command "$3" --argjson env "$4" --argjson ports "$5" \
    --argjson probe "$6" --argjson mounts "$7" --arg uid "$uid" --argjson init "$init_list" '
  [ { apiVersion: "v1", kind: "Service", metadata: { name: $name },
      spec: { selector: { "stakater.com/functional": $name }, ports: [ $ports[] | { port: ., targetPort: . } ] } },
    { apiVersion: "v1", kind: "Pod",
      metadata: { name: $name, labels: { "stakater.com/functional": $name, "stakater.com/no-internet": "true" } },
      spec: {
        restartPolicy: "Never", automountServiceAccountToken: false, enableServiceLinks: false, terminationGracePeriodSeconds: 5,
        securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
        initContainers: $init,
        volumes: [ $mounts[] | { name: (.mountPath | ltrimstr("/") | gsub("/"; "-")), emptyDir: {} } ],
        containers: [ { name: "main", image: $image, imagePullPolicy: "IfNotPresent", command: $command, env: $env,
          volumeMounts: [ $mounts[] | { name: (.mountPath | ltrimstr("/") | gsub("/"; "-")), mountPath: .mountPath } ],
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
          readinessProbe: ($probe + { periodSeconds: 2, failureThreshold: 90 }) } ] } } ]
  | { apiVersion: "v1", kind: "List", items: . }'
}

# PostgreSQL: initdb on first start, the role and database Harbor's core
# migrates; nss_wrapper gives the arbitrary UID a passwd entry (as images/pgbouncer).
# shellcheck disable=SC2016 # expanded by the pod's shell
pg_start='set -e
echo "postgres:x:$(id -u):0:PostgreSQL:/data:/bin/bash" >/tmp/passwd
export NSS_WRAPPER_PASSWD=/tmp/passwd NSS_WRAPPER_GROUP=/etc/group LD_PRELOAD=libnss_wrapper.so
if [ ! -s /data/pgdata/PG_VERSION ]; then
  initdb -D /data/pgdata -U postgres --auth-local=trust --auth-host=scram-sha-256 >/dev/null
  echo "host all all all scram-sha-256" >>/data/pgdata/pg_hba.conf
  printf "%s\n" "create role harbor login password '"'"'$HARBOR_DB_PASSWORD'"'"'" "create database registry owner harbor" |
    postgres --single -D /data/pgdata postgres >/dev/null
fi
exec postgres -D /data/pgdata -c listen_addresses="*" -c unix_socket_directories=/tmp -c max_connections=300'
want database || pg_start=""
[ -z "$pg_start" ] || pod_spec harbor-database "$POSTGRES" "$(jq -nc --arg s "$pg_start" '["/bin/bash","-c",$s]')" \
  '[{"name":"HARBOR_DB_PASSWORD","valueFrom":{"secretKeyRef":{"name":"harbor-database","key":"password"}}}]' '[5432]' \
  '{"exec":{"command":["pg_isready","-h","/tmp","-U","postgres"]}}' '[{"mountPath":"/data"},{"mountPath":"/tmp"}]' |
  kubectl -n "$NS" apply -f - >/dev/null || die "could not start PostgreSQL"

! want valkey || pod_spec harbor-valkey "$VALKEY" '["valkey-server","--protected-mode","no","--save","","--appendonly","no"]' '[]' '[6379]' \
  '{"exec":{"command":["valkey-cli","PING"]}}' '[{"mountPath":"/data"}]' |
  kubectl -n "$NS" apply -f - >/dev/null || die "could not start Valkey"
want s3 || {
  echo "ok   - Harbor's fixtures are up:$FIXTURES"
  exit 0
}

pod_spec harbor-s3 "$SEAWEEDFS" '["/usr/bin/weed","mini","-dir=/data"]' \
  '[{"name":"AWS_ACCESS_KEY_ID","valueFrom":{"secretKeyRef":{"name":"harbor-s3","key":"AWS_ACCESS_KEY_ID"}}},{"name":"AWS_SECRET_ACCESS_KEY","valueFrom":{"secretKeyRef":{"name":"harbor-s3","key":"AWS_SECRET_ACCESS_KEY"}}}]' \
  '[8333]' '{"httpGet":{"path":"/healthz","port":8333}}' '[{"mountPath":"/data"},{"mountPath":"/tmp"}]' |
  kubectl -n "$NS" apply -f - >/dev/null || die "could not start SeaweedFS"

for p in harbor-database harbor-valkey harbor-s3; do
  want "${p#harbor-}" || continue
  kubectl -n "$NS" wait --for=condition=Ready "pod/$p" --timeout="$((TIMEOUT * 3))s" >/dev/null 2>&1 || {
    kubectl -n "$NS" logs "$p" --all-containers --tail=30 >&2 || true
    die "$p did not become Ready"
  }
done

# The bucket, as an ObjectBucketClaim would have made it.
client_pod "$NS" harbor-s3-client "$uid" "$AWS_CLI" || die "the AWS CLI client did not start"
key=$(secret_value harbor-s3 AWS_ACCESS_KEY_ID)
sk=$(secret_value harbor-s3 AWS_SECRET_ACCESS_KEY)
s3() {
  kubectl -n "$NS" exec harbor-s3-client -- env AWS_ACCESS_KEY_ID="$key" AWS_SECRET_ACCESS_KEY="$sk" \
    AWS_DEFAULT_REGION=us-east-1 AWS_PAGER= HOME=/tmp aws --endpoint-url http://harbor-s3:8333 "$@"
}
for bucket in $BUCKETS; do
  made() { s3 s3api head-bucket --bucket "$bucket" >/dev/null 2>&1 || s3 s3api create-bucket --bucket "$bucket" >/dev/null 2>&1; }
  eventually "$((TIMEOUT * 2))" made || die "could not make the bucket $bucket"
done
kubectl -n "$NS" delete pod harbor-s3-client --wait=false >/dev/null 2>&1 || true
echo "ok   - Harbor's fixtures are up:$FIXTURES (SeaweedFS's S3 with the bucket(s) $BUCKETS)"
