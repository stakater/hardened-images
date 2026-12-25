#!/usr/bin/env bats
# Functional test for the Barman Cloud plugin (ADR-010, issue #118): back a
# small PostgreSQL database up to an object store through the plugin, and
# restore it into a new cluster.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has cert-manager, CloudNativePG (our build), an S3 store
# (RustFS) and the plugin under test up in the namespace, which enforces
# restricted pod security. The PostgreSQL pods run Red Hat's hardened
# PostgreSQL (POSTGRESQL_IMAGE) and, put there by the plugin, upstream's
# sidecar image (BARMAN_CLOUD_SIDECAR_IMAGE): Barman Cloud is Python, which
# the factory does not build yet, so the sidecar is a fixture here.
#
# Control: before the backup, the bucket holds no base backup of the cluster.
# Every name carries this run's id, and the clusters are deleted at the end,
# so the test passes again in the same namespace (scripts/smoke-test.sh runs
# it twice, then once more with the plugin replaced by a do-nothing image,
# where it must fail).
# bats runs the cases in this order; each starts from what the last left.

PLUGIN=barman-cloud.cloudnative-pg.io

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export PG=${POSTGRESQL_IMAGE:?POSTGRESQL_IMAGE must be set (tools.env)}
  export SIDECAR=${BARMAN_CLOUD_SIDECAR_IMAGE:?BARMAN_CLOUD_SIDECAR_IMAGE must be set (test-pins.env)}
  VERSION=${TEST_PACKAGE_VERSION:?TEST_PACKAGE_VERSION must be set (the upstream version)}
  export VERSION=${VERSION#v}
  run_id=$(date +%s)
  export SRC="src-$run_id" DST="dst-$run_id" BACKUP="backup-$run_id"
  # The object store every run uses; each run's cluster has its own folder in
  # it, named after the cluster.
  kubectl -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata: { name: store }
spec:
  configuration:
    destinationPath: s3://backups/
    endpointURL: http://s3:9000
    s3Credentials:
      accessKeyId: { name: s3, key: ACCESS_KEY_ID }
      secretAccessKey: { name: s3, key: ACCESS_SECRET_KEY }
    wal: { compression: gzip }
EOF
}

teardown_file() {
  kubectl -n "$NS" delete clusters.postgresql.cnpg.io "$SRC" "$DST" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete backups.postgresql.cnpg.io "$BACKUP" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

field() { kubectl -n "$NS" get clusters.postgresql.cnpg.io "$1" -o jsonpath="$2" 2>/dev/null || true; }
primary() { field "$1" '{.status.currentPrimary}'; }
healthy() { [ "$(field "$1" '{.status.phase}')/$(field "$1" '{.status.readyInstances}')" = "Cluster in healthy state/1" ]; }
archiving() { [ "$(field "$1" '{.status.conditions[?(@.type=="ContinuousArchiving")].status}')" = True ]; }
# One query on a cluster's primary. Each step has a deadline, and its errors
# are kept: on OpenShift (run 50587894848, issue #546) one exec into the
# restored primary sat silent for ten minutes, then gave nothing, and the
# error, thrown away here, was all that could have said why.
sql() {
  bounded 60 kubectl -n "$NS" exec "$(primary "$1")" -c postgres -- \
    psql -X -tAc "$2" "dbname=app connect_timeout=10 options='-c statement_timeout=30s'"
}
restored() { sql "$DST" 'select count(*) from functional' >/dev/null 2>&1; }
backup_phase() { kubectl -n "$NS" get backups.postgresql.cnpg.io "$BACKUP" -o jsonpath='{.status.phase}' 2>/dev/null || true; }
backup_completed() { [ "$(backup_phase)" = completed ]; }
# Red Hat's image runs PostgreSQL as user 999, not the 26 the operator assumes.
apply_cluster() { # <name> <extra spec as JSON>
  jq -n --arg name "$1" --arg pg "$PG" --argjson extra "$2" '{
    apiVersion: "postgresql.cnpg.io/v1", kind: "Cluster", metadata: { name: $name },
    spec: ({ instances: 1, imageName: $pg, postgresUID: 999, postgresGID: 999, storage: { size: "1Gi" } } + $extra) }' |
    kubectl -n "$NS" apply -f -
}
# How many objects the bucket holds under a prefix, asked over S3 from the
# plugin's sidecar in the source cluster's pod (it has Python and boto3).
s3_count() { # <prefix>
  local key secret
  key=$(kubectl -n "$NS" get secret s3 -o jsonpath='{.data.ACCESS_KEY_ID}' | base64 -d)
  secret=$(kubectl -n "$NS" get secret s3 -o jsonpath='{.data.ACCESS_SECRET_KEY}' | base64 -d)
  kubectl -n "$NS" exec "$(primary "$SRC")" -c plugin-barman-cloud -- /venv/bin/python3 -c '
import sys, boto3
endpoint, key, secret, prefix = sys.argv[1:5]
s3 = boto3.client("s3", endpoint_url=endpoint, region_name="us-east-1", aws_access_key_id=key, aws_secret_access_key=secret)
n = 0
try:
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket="backups", Prefix=prefix):
        n += len(page.get("Contents", []))
except s3.exceptions.NoSuchBucket:
    pass
print(n)' http://s3:9000 "$key" "$secret" "$1" 2>/dev/null
}
archived() { # <WAL file name>: the primary reports it archived (names of one timeline sort in order)
  local last
  last=$(sql "$SRC" 'select coalesce(last_archived_wal, $$$$) from pg_stat_archiver')
  [ -n "$last" ] && [[ ! "$last" < "$1" ]]
}

@test "a cluster that names the plugin starts on Red Hat's PostgreSQL with the plugin's sidecar, and archives its WAL through it" {
  apply_cluster "$SRC" "$(jq -cn --arg p "$PLUGIN" '{
    bootstrap: { initdb: { database: "app", owner: "app" } },
    plugins: [ { name: $p, isWALArchiver: true, parameters: { barmanObjectName: "store" } } ] }')"
  eventually $((TIMEOUT * 4)) healthy "$SRC"
  run kubectl -n "$NS" get pod "$(primary "$SRC")" -o jsonpath='{.spec.initContainers[?(@.name=="plugin-barman-cloud")].image}'
  assert_output "$SIDECAR"
  eventually $((TIMEOUT * 2)) archiving "$SRC"
}

@test "the operator talks to the plugin under test: the Cluster reports the plugin's version" {
  run field "$SRC" "{.status.pluginStatus[?(@.name==\"$PLUGIN\")].version}"
  assert_output "$VERSION"
}

@test "control: before the backup, the bucket holds no base backup of the cluster" {
  sql "$SRC" 'create table functional (x int); insert into functional select generate_series(1, 3)'
  run s3_count "$SRC/base/"
  assert_success
  assert_output 0
}

@test "a Backup through the plugin completes and puts a base backup in the bucket" {
  jq -n --arg name "$BACKUP" --arg cluster "$SRC" --arg p "$PLUGIN" '{
    apiVersion: "postgresql.cnpg.io/v1", kind: "Backup", metadata: { name: $name },
    spec: { cluster: { name: $cluster }, method: "plugin", pluginConfiguration: { name: $p } } }' |
    kubectl -n "$NS" apply -f -
  eventually $((TIMEOUT * 3)) backup_completed
  run s3_count "$SRC/base/"
  assert_success
  refute_output 0
  refute_output ""
}

@test "a row written after the backup reaches the bucket in the WAL archive" {
  sql "$SRC" 'insert into functional values (4)'
  wal=$(sql "$SRC" 'select pg_walfile_name(pg_switch_wal())')
  [ -n "$wal" ]
  eventually $((TIMEOUT * 2)) archived "$wal"
}

@test "a new cluster restored from the bucket has every row: the base backup's and the archived WAL's" {
  apply_cluster "$DST" "$(jq -cn --arg p "$PLUGIN" --arg src "$SRC" '{
    bootstrap: { recovery: { source: "origin" } },
    externalClusters: [ { name: "origin", plugin: { name: $p, parameters: { barmanObjectName: "store", serverName: $src } } } ] }')"
  eventually $((TIMEOUT * 5)) healthy "$DST"
  # Healthy once is not settled: the first primary is made while the Cluster
  # has no current primary yet, so the plugin gives it its sidecar for the
  # restore; once it has one, the sidecar is no longer wanted and the operator
  # replaces the pod (upstream's lifecycle.go, shouldInjectBarmanSidecar; the
  # UpgradingInstance event of run 50587894848). Ask until the restored
  # database answers, for a bounded time; the rows it answers with decide.
  # Nothing writes to this cluster, so waiting cannot make a lost row appear.
  eventually $((TIMEOUT * 2)) restored || true
  run sql "$DST" 'select string_agg(x::text, $$,$$ order by x) from functional'
  assert_output "1,2,3,4"
}
