#!/usr/bin/env bats
# bats file_tags=stack
#
# One server's move from Docker's official PostgreSQL 18 (DOCKER_POSTGRESQL_IMAGE,
# what MTO runs a copy of) to our 18 (OURS), on the same volume, without
# CloudNativePG: one pod at a time, as a chart's StatefulSet would run it. The
# cases run in this order; each starts from what the last left.
#
# The official image makes its databases in en_US.utf8, so unlike a
# CloudNativePG cluster every text index must be rebuilt. Ours has no entrypoint
# that runs initdb: for an existing volume it needs only the data directory, and
# a passwd entry for the UID the cluster assigns, through nss_wrapper.

setup_file() {
  export NS=${NS:?} TIMEOUT=${TIMEOUT:-90} OFFICIAL=${DOCKER_POSTGRESQL_IMAGE:?} OURS=${OURS:?}
  export POD=official-swap ROWS=20000 DATA=/var/lib/postgresql/18/docker
}

teardown_file() {
  kubectl -n "$NS" delete pod "$POD" --ignore-not-found --grace-period=5 >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pvc "$POD" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

# <image> <shell that starts the server>: restricted, as an arbitrary UID.
server() {
  jq -n --arg pod "$POD" --arg image "$1" --arg start "$2" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "PersistentVolumeClaim", metadata: { name: $pod },
      spec: { accessModes: [ "ReadWriteOnce" ], resources: { requests: { storage: "1Gi" } } } },
    { apiVersion: "v1", kind: "Pod", metadata: { name: $pod, labels: { "stakater.com/no-internet": "true" } },
      spec: { restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 60,
        securityContext: { runAsNonRoot: true, runAsUser: 1000680000, runAsGroup: 0, fsGroup: 0, seccompProfile: { type: "RuntimeDefault" } },
        volumes: [ { name: "data", persistentVolumeClaim: { claimName: $pod } }, { name: "tmp", emptyDir: {} }, { name: "run", emptyDir: {} } ],
        containers: [ { name: "postgres", image: $image, command: [ "/bin/bash", "-c", $start ],
          env: [ { name: "POSTGRES_PASSWORD", value: "stack-test-only" } ],
          volumeMounts: [ { name: "data", mountPath: "/var/lib/postgresql" }, { name: "tmp", mountPath: "/tmp" }, { name: "run", mountPath: "/var/run/postgresql" } ],
          readinessProbe: { exec: { command: [ "pg_isready", "-h", "127.0.0.1", "-U", "postgres" ] }, periodSeconds: 2 },
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } } ] } } ] }' |
    kubectl -n "$NS" apply -f -
  kubectl -n "$NS" wait --for=condition=Ready "pod/$POD" --timeout="$((TIMEOUT * 3))s" || {
    kubectl -n "$NS" logs "$POD" --tail=20
    return 1
  }
}
psql_() { kubectl -n "$NS" exec -i "$POD" -- psql -X -h /var/run/postgresql -U postgres -v ON_ERROR_STOP=1 -At "$@"; }
sql() { psql_ -c "$1" 2>/dev/null; }
digest() { sql "select md5(string_agg(id || w || icu, ',' order by id)) from words"; }

@test "Docker's official image holds a database in en_US with every extension it offers" {
  server "$OFFICIAL" "exec docker-entrypoint.sh postgres -c shared_preload_libraries=pg_stat_statements"
  run sql "select datcollate from pg_database where datname = 'postgres'"
  assert_output en_US.utf8
  sql "do \$\$ declare e text; begin for e in select name from pg_available_extensions loop
    execute format('create extension if not exists %I cascade', e); end loop; end \$\$"
  sql "create table words (id int primary key, w text, icu text collate \"en-x-icu\");
    insert into words select i, x, x from (
      select i, substr(md5(i::text), 1, 3) || chr(32 + i % 90) || chr(192 + i % 400) || i as x from generate_series(1, $ROWS) i) s;
    create index words_w on words (w); create index words_icu on words (icu)"
  digest >"$BATS_FILE_TMPDIR/digest"
  [ -s "$BATS_FILE_TMPDIR/digest" ]
}

@test "preflight: nothing blocks the swap, and both text indexes are to be rebuilt" {
  run psql_ <"$BATS_TEST_DIRNAME/preflight.sql"
  assert_success
  refute_line --partial "blocker|"
  refute_line --partial "upgrade|"
  assert_line --partial 'reindex|index words_w (pg_catalog."default")|'
  assert_line --partial 'reindex|index words_icu (pg_catalog."en-x-icu")|'
}

@test "the swap: our image serves the same volume under the same arbitrary UID, with every row" {
  before=$(sql "select system_identifier from pg_control_system()")
  kubectl -n "$NS" delete pod "$POD" --timeout=120s
  # shellcheck disable=SC2016 # expanded by the pod's shell, not this one
  server "$OURS" 'echo "postgres:x:$(id -u):0:PostgreSQL:/var/lib/postgresql:/bin/bash" >/tmp/passwd
    export NSS_WRAPPER_PASSWD=/tmp/passwd NSS_WRAPPER_GROUP=/etc/group LD_PRELOAD=libnss_wrapper.so
    exec postgres -D '"$DATA"' -c shared_preload_libraries=pg_stat_statements -c unix_socket_directories=/var/run/postgresql'
  run sql "select system_identifier from pg_control_system()"
  assert_output "$before"
  run sql "select version()"
  assert_output --partial "Red Hat"
  assert_equal "$(digest)" "$(cat "$BATS_FILE_TMPDIR/digest")"
}

@test "after the swap: preflight was right, the sorting is another version's, and a rebuild settles it" {
  run sql "select datcollversion <> pg_database_collation_actual_version(oid) from pg_database where datname = 'postgres'"
  assert_output t
  for i in words_w words_icu; do sql "reindex index concurrently $i"; done
  sql 'alter collation "en-x-icu" refresh version'
  sql "alter database postgres refresh collation version"
  run sql "select datcollversion = pg_database_collation_actual_version(oid) from pg_database where datname = 'postgres'"
  assert_output t
  run sql "select count(bt_index_check(indexrelid, true)) from pg_index where indrelid = 'words'::regclass"
  assert_output 3
}

@test "after the swap: every extension it came with is in our image and works, and it gains pgvector" {
  run sql "select count(*) from pg_extension e left join pg_available_extensions a on a.name = e.extname where a.name is null"
  assert_output 0
  run sql "select encode(digest('abc', 'sha256'), 'hex'), similarity('word', 'two words') > 0"
  assert_output "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad|t"
  sql "create extension vector"
  run sql "select '[1,2,3]'::vector <-> '[1,2,4]'"
  assert_output 1
}
