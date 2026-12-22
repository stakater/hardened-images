#!/usr/bin/env bats
# CloudNativePG (our build) running Red Hat's hardened PostgreSQL, one major
# version per run (stacks/cnpg-redhat-postgres/test.sh starts one run per
# major). Story D.1 (SA-10296, approved 2026-12-14): CNPG runs hi/postgresql
# 17 and 18; docs/planning/d1-cnpg-redhat-postgres.md.
#
# Every feature a product uses is its own case, on a three-instance cluster
# under restricted pod security with no route to the internet: bootstrap,
# TLS, the -rw and -ro services, streaming replication, a declarative role
# and Database, pg_stat_statements, a minor update, switchover, failover,
# scaling, backup through our plugin-barman-cloud to our SeaweedFS,
# point-in-time recovery, and a logical import into a new cluster on the next
# major (the supported way to move majors). Then a recorded known gap
# (SA-10306): an in-place major upgrade stops at CNPG's copy of the old
# installation; that case fails when Red Hat's image stops blocking it.
# Controls: the namespace cannot reach the internet, a broken
# operand image never bootstraps, and the client checks the server's
# certificate.
# bats runs the cases in this order; each starts from what the last left.
#
# PG_OPERAND=factory (stacks/cnpg-factory-postgres, story D.2) runs the same
# cases with our own PostgreSQL images, plus what only they can pass:
# pgvector, pgaudit, and the in-place major upgrades (16 -> 18, 16 -> 17 and
# 17 -> 18) instead of the known gap. With Red Hat's images those cases are shown as skips.

PLUGIN=barman-cloud.cloudnative-pg.io

setup_file() {
  export NS=${NS:?NS must be set} CNPG=${CNPG:?CNPG must be set} TIMEOUT=${TIMEOUT:-90}
  export MAJOR=${PG_MAJOR:?} IMAGE=${PG_IMAGE:?} PREVIOUS=${PG_PREVIOUS:?} NEXT=${PG_NEXT:-} VIA=${PG_VIA:-} STEP="step-$PG_MAJOR" OPERAND=${PG_OPERAND:-redhat}
  export C="pg$MAJOR" CLIENT="client-$MAJOR"
  export BROKEN="broken-$MAJOR" PITR="pitr-$MAJOR" IMPORT="import-$MAJOR" STORE="store-$MAJOR" BACKUP="backup-$MAJOR"
  kubectl -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata: { name: reporter-$MAJOR }
type: kubernetes.io/basic-auth
stringData: { username: reporter, password: stack-test-only-$MAJOR }
---
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata: { name: $STORE }
spec:
  configuration:
    destinationPath: s3://backups-$MAJOR/
    endpointURL: http://seaweedfs:8333
    s3Credentials:
      accessKeyId: { name: seaweedfs, key: ACCESS_KEY_ID }
      secretAccessKey: { name: seaweedfs, key: ACCESS_SECRET_KEY }
    wal: { compression: gzip }
---
apiVersion: v1
kind: Pod
metadata: { name: $CLIENT, labels: { stakater.com/no-internet: "true" } }
spec:
  automountServiceAccountToken: false
  securityContext: { runAsNonRoot: true, runAsUser: 1000680000, runAsGroup: 0, seccompProfile: { type: RuntimeDefault } }
  containers:
    - name: client
      image: $IMAGE
      command: [sleep, "36000"]
      securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
      volumeMounts: [ { name: tmp, mountPath: /tmp } ]
  volumes: [ { name: tmp, emptyDir: {} } ]
EOF
  kubectl -n "$NS" wait --for=condition=Ready "pod/$CLIENT" --timeout=300s >/dev/null
}

teardown_file() {
  kubectl -n "$NS" delete clusters.postgresql.cnpg.io "$C" "$BROKEN" "$PITR" "$IMPORT" "$STEP" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete databases.postgresql.cnpg.io "reports-$MAJOR" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete imagecatalogs.postgresql.cnpg.io "$BROKEN" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete backups.postgresql.cnpg.io "$BACKUP" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pod "$CLIENT" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../scripts/functional-lib.sh"
}

field() { # [cluster] <jsonpath>
  local c=$C
  [ $# -eq 2 ] && c=$1 && shift
  kubectl -n "$NS" get clusters.postgresql.cnpg.io "$c" -o jsonpath="$1" 2>/dev/null || true
}
healthy() { # <cluster> <instances>
  [ "$(field "$1" '{.status.phase}')/$(field "$1" '{.status.readyInstances}')" = "Cluster in healthy state/$2" ]
}
primary() { field '{.status.currentPrimary}'; }
instances() { kubectl -n "$NS" get pods -l "cnpg.io/cluster=${1:-$C},cnpg.io/podRole=instance" -o name 2>/dev/null | sed 's#^pod/##'; }
replicas() { instances | grep -vx "$(primary)"; }
# As the superuser, over the pod's local socket. -U postgres: the pod runs
# as UID 26, which this image names postgres_fedora, and psql would log in
# as that role, which does not exist.
sql() { kubectl -n "$NS" exec "$1" -c postgres -- psql -X -U postgres -d "${3:-app}" -tAc "$2" 2>/dev/null; }
# As an ordinary client from another pod, over TLS, checking the server's
# certificate against the cluster's CA: <host> <user> <password> <db> <sql>.
client() {
  kubectl -n "$NS" exec "$CLIENT" -- env PGPASSWORD="$3" PGCONNECT_TIMEOUT=10 psql -X -tA \
    "host=$1 port=5432 user=$2 dbname=$4 sslmode=verify-full sslrootcert=/tmp/ca.crt" -c "$5" 2>&1
}
secret() { kubectl -n "$NS" get secret "$1" -o jsonpath="{.data.$2}" | base64 -d; }
app() { client "$1" app "$(secret "$C-app" password)" app "$2"; }
count_on() { [ "$(sql "$1" 'select count(*) from stack')" = "$2" ]; }
pod_images() { kubectl -n "$NS" get pods -l "cnpg.io/cluster=$C,cnpg.io/podRole=instance" -o jsonpath='{range .items[*]}{.spec.containers[?(@.name=="postgres")].image}{"\n"}{end}' | sort -u; }
only_image() { [ "$(pod_images)" = "$1" ] && healthy "$C" 3; }
is_primary() { [ "$(primary)" = "$1" ]; }
not_primary() { [ -n "$(primary)" ] && [ "$(primary)" != "$1" ]; }
rows_through_ro() { [ "$(app "$C-ro" 'select pg_is_in_recovery()::text || count(*) from stack')" = "true$1" ]; }
streaming() { [ "$(sql "$(primary)" "select count(*) from pg_stat_replication where state = 'streaming'")" = "$1" ]; }
# "Healthy" is not "streaming": CloudNativePG's default readiness probe
# (pg_isready, docs/src/instance_manager.md at our pinned commit) marks a
# replica ready once it accepts connections, which a hot standby does while it
# still replays WAL fetched from the archive through the plugin's
# restore_command, before it connects to the primary. On a loaded runner that
# replay can outlast TIMEOUT (CI job 156663686073, SA-10576: healthy with
# four, then not three streaming within 90 s). So the wait for streaming has
# its own budget; a replica that never streams still fails it, and says why.
STREAM_WAIT_FACTOR=4
# What each side of replication reported, for a failed wait on streaming.
replication_state() {
  echo "--- the primary ($(primary)) sees, in pg_stat_replication:"
  sql "$(primary)" "select application_name || ' ' || state from pg_stat_replication"
  local p
  for p in $(replicas); do
    echo "--- $p: ready $(kubectl -n "$NS" get pod "$p" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)," \
      "wal receiver: $(sql "$p" "select coalesce((select status from pg_stat_wal_receiver), 'none')")," \
      "in recovery: $(sql "$p" 'select pg_is_in_recovery()')"
  done
}
db_applied() { [ "$(kubectl -n "$NS" get databases.postgresql.cnpg.io "reports-$MAJOR" -o jsonpath='{.status.applied}' 2>/dev/null)" = true ]; }
role_reconciled() { [ "$(sql "$(primary)" "select rolcanlogin from pg_roles where rolname = 'reporter'")" = t ]; }
init_failed() { [ "$(kubectl -n "$NS" get jobs -l "cnpg.io/cluster=$BROKEN" -o jsonpath='{.items[*].status.failed}' 2>/dev/null)" -ge 1 ] 2>/dev/null; }
backup_completed() { [ "$(kubectl -n "$NS" get backups.postgresql.cnpg.io "$BACKUP" -o jsonpath='{.status.phase}' 2>/dev/null)" = completed ]; }
archived() { # <WAL file name>: the primary reports it archived (names of one timeline sort in order)
  local last
  last=$(sql "$(primary)" 'select coalesce(last_archived_wal, $$$$) from pg_stat_archiver')
  [ -n "$last" ] && [[ ! "$last" < "$1" ]]
}
# "blocked" only from inside the pod: a failed kubectl exec is not a pass.
no_internet() {
  [ "$(kubectl -n "$NS" exec "$CLIENT" -- bash -c 'if timeout 5 bash -c "exec 3<>/dev/tcp/1.1.1.1/443"; then echo reached; else echo blocked; fi' 2>/dev/null)" = blocked ]
}
upgrade_pods() { kubectl -n "$NS" get pods -l "cnpg.io/cluster=$C,cnpg.io/jobRole=major-upgrade" -o name 2>/dev/null; }
# The upgrade job's "prepare" init container logged that it could not copy
# the old installation.
upgrade_copy_error() {
  local p
  for p in $(upgrade_pods); do
    kubectl -n "$NS" logs "$p" -c prepare 2>/dev/null |
      jq -Rr 'fromjson? | select(.msg == "Failed to copy the PostgreSQL installation") | .error' | head -n 1
  done
}
upgrade_copy_failed() {
  local p
  for p in $(upgrade_pods); do
    kubectl -n "$NS" logs "$p" -c prepare 2>/dev/null | grep -q 'Failed to copy the PostgreSQL installation' && return 0
  done
  return 1
}
# What a failed major upgrade left: the Cluster's phase and its upgrade job's
# containers (the "prepare" init container copies the old installation,
# found with pg_config, from the old image). With C set to another cluster
# (the import's), that cluster's phase and all its pods.
upgrade_state() {
  field "$C" '{.status.phase}: {.status.phaseReason}'
  echo
  local p sel="cnpg.io/cluster=$C,cnpg.io/jobRole=major-upgrade"
  [ "$C" = "pg$MAJOR" ] || sel="cnpg.io/cluster=$C"
  for p in $(kubectl -n "$NS" get pods -l "$sel" -o name 2>/dev/null); do
    echo "--- $p"
    kubectl -n "$NS" logs "$p" --all-containers --tail=15 2>&1 | cut -c1-400
  done
}
# One query on the restored cluster's current primary, with a deadline on
# each step and its errors kept (kubectl exec has no deadline of its own;
# bounded, scripts/functional-lib.sh).
pitr_sql() {
  bounded 60 kubectl -n "$NS" exec "$(field "$PITR" '{.status.currentPrimary}')" -c postgres -- \
    psql -X -U postgres -tAc "$1" "dbname=app connect_timeout=10 options='-c statement_timeout=30s'"
}
pitr_answers() { pitr_sql 'select count(*) from stack' >/dev/null 2>&1; }
tag_version() { local t=${1%@*}; echo "${t##*:}"; }

@test "control: a pod in the namespace reaches the cluster's API server but not the internet" {
  run kubectl -n "$NS" exec "$CLIENT" -- timeout 5 bash -c 'exec 3<>/dev/tcp/kubernetes.default.svc/443'
  assert_success
  # A network policy takes a moment to reach a new pod (scripts/smoke-test.sh
  # waits for it the same way); a cluster that never enforces it fails here.
  eventually "$TIMEOUT" no_internet
}

@test "control: a broken operand image (no PostgreSQL in it) never bootstraps" {
  kubectl -n "$NS" apply -f - <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: ImageCatalog
metadata: { name: $BROKEN }
spec: { images: [ { major: $MAJOR, image: "${UBI_MINIMAL_IMAGE:?}" } ] }
---
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata: { name: $BROKEN }
spec:
  instances: 1
  imageCatalogRef: { apiGroup: postgresql.cnpg.io, kind: ImageCatalog, name: $BROKEN, major: $MAJOR }
  storage: { size: 1Gi }
  inheritedMetadata: { labels: { stakater.com/no-internet: "true" } }
EOF
  eventually $((TIMEOUT * 3)) init_failed
  run field "$BROKEN" '{.status.readyInstances}'
  refute_output --regexp '^[1-9]'
  kubectl -n "$NS" delete clusters.postgresql.cnpg.io "$BROKEN" --wait=false
}

@test "bootstrap: three instances initialised from the operand image (the previous minor), each started by our operator" {
  jq -n --arg c "$C" --arg pg "$PREVIOUS" --arg p "$PLUGIN" --arg store "$STORE" --arg major "$MAJOR" '{
    apiVersion: "postgresql.cnpg.io/v1", kind: "Cluster", metadata: { name: $c },
    spec: {
      instances: 3, imageName: $pg, storage: { size: "1Gi" },
      inheritedMetadata: { labels: { "stakater.com/no-internet": "true" } },
      bootstrap: { initdb: { database: "app", owner: "app" } },
      postgresql: { parameters: { "pg_stat_statements.max": "1000", "pg_stat_statements.track": "all" } },
      managed: { roles: [ { name: "reporter", ensure: "present", login: true,
                            passwordSecret: { name: ("reporter-" + $major) } } ] },
      plugins: [ { name: $p, isWALArchiver: true, parameters: { barmanObjectName: $store } } ] } }' |
    kubectl -n "$NS" apply -f -
  eventually $((TIMEOUT * 8)) healthy "$C" 3
  for p in $(instances); do
    run kubectl -n "$NS" get pod "$p" -o jsonpath='{.spec.initContainers[?(@.name=="bootstrap-controller")].image}'
    assert_output "$CNPG"
    # CNPG's default postgresUID; the image has a user for it (Red Hat's:
    # postgres_fedora; ours: postgres).
    run kubectl -n "$NS" get pod "$p" -o jsonpath='{.spec.securityContext.runAsUser}'
    assert_output 26
  done
  run pod_images
  assert_output "$PREVIOUS"
  run sql "$(primary)" 'select current_setting($$server_version_num$$)::int / 10000'
  assert_output "$MAJOR"
}

@test "TLS: a client checking the server's certificate writes through the -rw service, over TLS" {
  kubectl -n "$NS" get secret "$C-ca" -o jsonpath='{.data.ca\.crt}' | base64 -d |
    kubectl -n "$NS" exec -i "$CLIENT" -- sh -c 'cat > /tmp/ca.crt'
  run app "$C-rw" 'create table stack (x int); insert into stack values (1); select ssl from pg_stat_ssl where pid = pg_backend_pid()'
  assert_success
  assert_output --partial t
  run app "$C-rw" 'select pg_is_in_recovery()::text || count(*) from stack'
  assert_output false1
}

@test "control: the client refuses the server under a name its certificate does not carry" {
  ip=$(kubectl -n "$NS" get pod "$(primary)" -o jsonpath='{.status.podIP}')
  run app "$ip" 'select 1'
  assert_failure
  assert_output --partial 'server certificate'
}

@test "the -ro service reaches a replica, which has the row" {
  eventually "$TIMEOUT" rows_through_ro 1
}

@test "streaming replication: both replicas stream from the primary, and a row written on it reaches both" {
  eventually $((TIMEOUT * STREAM_WAIT_FACTOR)) streaming 2 || { replication_state; false; }
  sql "$(primary)" 'insert into stack values (2)'
  for r in $(replicas); do
    eventually "$TIMEOUT" count_on "$r" 2
    run sql "$r" 'select pg_is_in_recovery()'
    assert_output t
  done
}

@test "a declarative role (managed.roles) and a Database with an extension: the role logs in to its database" {
  eventually "$TIMEOUT" role_reconciled
  jq -n --arg c "$C" --arg major "$MAJOR" '{
    apiVersion: "postgresql.cnpg.io/v1", kind: "Database", metadata: { name: ("reports-" + $major) },
    spec: { cluster: { name: $c }, name: "reports", owner: "reporter",
            extensions: [ { name: "pg_stat_statements", ensure: "present" } ] } }' |
    kubectl -n "$NS" apply -f -
  eventually "$TIMEOUT" db_applied
  run client "$C-rw" reporter "stack-test-only-$MAJOR" reports 'select current_user || $$@$$ || current_database()'
  assert_output reporter@reports
}

@test "pg_stat_statements: preloaded by the operator, and it records a query" {
  run sql "$(primary)" 'show shared_preload_libraries'
  assert_output --partial pg_stat_statements
  client "$C-rw" reporter "stack-test-only-$MAJOR" reports 'select 4242 as stack_marker'
  run client "$C-rw" reporter "stack-test-only-$MAJOR" reports \
    "select count(*) > 0 from pg_stat_statements where query like '%stack_marker%'"
  assert_output t
}

factory() { [ "$OPERAND" = factory ] || skip "not applicable: $1"; }
nearest() { # <cluster's pod>: the row nearest to [3,1,2], through pgvector
  sql "$1" "select id from items order by embedding <-> '[3,1,2]' limit 1"
}
replica_has_items() { [ "$(sql "$1" "select id from items order by embedding <-> '[4,4,7]' limit 1")" = 2 ]; }

# The table belongs to the application's owner, as an application's data
# does: the logical import dumps the database as that user (it could not read
# a table of the superuser's; seen in CI run 49515868883).
@test "pgvector: CREATE EXTENSION vector, and a nearest-neighbour query returns the expected row" {
  factory "Red Hat's image has no pgvector (D.1)"
  run sql "$(primary)" "create extension vector; create table items (id int, embedding vector(3));
    insert into items values (1, '[1,2,3]'), (2, '[4,5,6]'), (3, '[0,0,1]');
    create index on items using hnsw (embedding vector_l2_ops); alter table items owner to app"
  assert_success
  run nearest "$(primary)"
  assert_output 1
  for r in $(replicas); do eventually "$TIMEOUT" replica_has_items "$r"; done
}

@test "minor update: every instance rolls to the newest minor, and the data stays" {
  [ "$PREVIOUS" != "$IMAGE" ] || skip "not applicable: one minor of this major is built from this checkout, so there is no previous one to start from"
  kubectl -n "$NS" patch clusters.postgresql.cnpg.io "$C" --type=merge -p "{\"spec\":{\"imageName\":\"$IMAGE\"}}"
  eventually $((TIMEOUT * 8)) only_image "$IMAGE"
  run sql "$(primary)" 'show server_version'
  assert_output --partial "$(tag_version "$IMAGE")"
  run app "$C-rw" 'select count(*) from stack'
  assert_output 2
}

@test "switchover: a replica asked to become primary does, the -rw service follows it, and it takes writes" {
  old=$(primary) target=$(replicas | head -n 1)
  kubectl -n "$NS" patch clusters.postgresql.cnpg.io "$C" --subresource=status --type=merge \
    -p "{\"status\":{\"targetPrimary\":\"$target\",\"phase\":\"Switchover in progress\",\"phaseReason\":\"stack test\"}}"
  eventually $((TIMEOUT * 2)) is_primary "$target"
  eventually $((TIMEOUT * 4)) healthy "$C" 3
  eventually "$TIMEOUT" app "$C-rw" 'insert into stack values (3)'
  run sql "$target" 'select pg_is_in_recovery()::text || count(*) from stack'
  assert_output false3
  eventually "$TIMEOUT" count_on "$old" 3
}

@test "failover: deleting the primary's pod promotes a replica, the data survives, and all three are back" {
  old=$(primary)
  kubectl -n "$NS" delete pod "$old" --wait=false
  eventually $((TIMEOUT * 2)) not_primary "$old"
  eventually "$TIMEOUT" app "$C-rw" 'insert into stack values (4)'
  eventually $((TIMEOUT * 4)) healthy "$C" 3
  run app "$C-rw" 'select count(*) from stack'
  assert_output 4
  eventually "$TIMEOUT" count_on "$old" 4
}

@test "scale up to four instances: the new one is a streaming replica with the data; and back down to three" {
  kubectl -n "$NS" patch clusters.postgresql.cnpg.io "$C" --type=merge -p '{"spec":{"instances":4}}'
  eventually $((TIMEOUT * 6)) healthy "$C" 4
  eventually $((TIMEOUT * STREAM_WAIT_FACTOR)) streaming 3 || { replication_state; false; }
  for r in $(replicas); do eventually "$TIMEOUT" count_on "$r" 4; done
  kubectl -n "$NS" patch clusters.postgresql.cnpg.io "$C" --type=merge -p '{"spec":{"instances":3}}'
  eventually $((TIMEOUT * 4)) healthy "$C" 3
  run instances
  assert_equal "$(printf '%s\n' "$output" | grep -c .)" 3
}

@test "backup: a Backup through our plugin-barman-cloud to our SeaweedFS completes" {
  jq -n --arg name "$BACKUP" --arg c "$C" --arg p "$PLUGIN" '{
    apiVersion: "postgresql.cnpg.io/v1", kind: "Backup", metadata: { name: $name },
    spec: { cluster: { name: $c }, method: "plugin", pluginConfiguration: { name: $p } } }' |
    kubectl -n "$NS" apply -f -
  eventually $((TIMEOUT * 4)) backup_completed
}

@test "point-in-time recovery: a new cluster restored to a moment between two writes has the first and not the second" {
  sql "$(primary)" 'insert into stack values (5)'
  target=$(sql "$(primary)" "select to_char(clock_timestamp() at time zone 'utc', 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"')")
  [ -n "$target" ]
  sleep 2
  sql "$(primary)" 'insert into stack values (6)'
  wal=$(sql "$(primary)" 'select pg_walfile_name(pg_switch_wal())')
  eventually $((TIMEOUT * 2)) archived "$wal"
  jq -n --arg name "$PITR" --arg pg "$IMAGE" --arg p "$PLUGIN" --arg store "$STORE" --arg src "$C" --arg target "$target" '{
    apiVersion: "postgresql.cnpg.io/v1", kind: "Cluster", metadata: { name: $name },
    spec: { instances: 1, imageName: $pg, storage: { size: "1Gi" },
      inheritedMetadata: { labels: { "stakater.com/no-internet": "true" } },
      bootstrap: { recovery: { source: "origin", recoveryTarget: { targetTime: $target } } },
      externalClusters: [ { name: "origin", plugin: { name: $p, parameters: { barmanObjectName: $store, serverName: $src } } } ] } }' |
    kubectl -n "$NS" apply -f -
  eventually $((TIMEOUT * 8)) healthy "$PITR" 1
  # Healthy once is not settled: the restored cluster's first primary is
  # made while the Cluster has no current primary yet, so the plugin gives
  # it its sidecar for the restore; once it has one, the sidecar is no
  # longer wanted and the operator replaces the pod (upstream's
  # lifecycle.go, shouldInjectBarmanSidecar; the same race failed
  # plugin-barman-cloud's test, issue #546, SA-10559). Ask until the
  # restored database answers, for a bounded time; the rows it answers with
  # decide. Nothing writes to this cluster, so waiting cannot make a lost
  # row appear or a row past the target vanish.
  eventually $((TIMEOUT * 2)) pitr_answers || true
  run pitr_sql 'select string_agg(x::text, $$,$$ order by x) from stack'
  assert_output "1,2,3,4,5"
  kubectl -n "$NS" delete clusters.postgresql.cnpg.io "$PITR" --wait=false
}

@test "logical import, the supported way to move a major: a new cluster on the next major (on the newest, the same) imports the database, and the data arrives" {
  target=${NEXT:-$IMAGE}
  target_major=$(tag_version "$target")
  target_major=${target_major%%.*}
  jq -n --arg name "$IMPORT" --arg pg "$target" --arg src "$C" '{
    apiVersion: "postgresql.cnpg.io/v1", kind: "Cluster", metadata: { name: $name },
    spec: { instances: 1, imageName: $pg, storage: { size: "1Gi" },
      inheritedMetadata: { labels: { "stakater.com/no-internet": "true" } },
      bootstrap: { initdb: { database: "app", owner: "app",
        import: { type: "microservice", databases: [ "app" ], source: { externalCluster: "origin" } } } },
      externalClusters: [ { name: "origin",
        connectionParameters: { host: ($src + "-rw"), user: "app", dbname: "app", sslmode: "verify-full" },
        password: { name: ($src + "-app"), key: "password" },
        sslRootCert: { name: ($src + "-ca"), key: "ca.crt" } } ] } }' |
    kubectl -n "$NS" apply -f -
  eventually $((TIMEOUT * 8)) healthy "$IMPORT" 1 || { C=$IMPORT upgrade_state; false; }
  pod=$(field "$IMPORT" '{.status.currentPrimary}')
  run sql "$pod" 'select current_setting($$server_version_num$$)::int / 10000'
  assert_output "$target_major"
  run sql "$pod" 'select string_agg(x::text, $$,$$ order by x) from stack'
  assert_output "1,2,3,4,5,6"
  kubectl -n "$NS" delete clusters.postgresql.cnpg.io "$IMPORT" --wait=false
}

audit_preloaded() { [[ "$(sql "$(primary)" 'show shared_preload_libraries')" == *pgaudit* ]] && healthy "$C" 3; }
# CloudNativePG parses pgaudit's lines into JSON (logger "pgaudit", the
# fields under record.audit; its logpipe/pgaudit.go), so the log holds no
# literal "AUDIT: SESSION" (seen in CI run 49534886333).
audited() { # <object name>: the primary's log has a SESSION audit record of a DDL statement naming it
  kubectl -n "$NS" logs "$(primary)" -c postgres 2>/dev/null |
    jq -Rr --arg obj "$1" 'fromjson? | select(.logger == "pgaudit") | .record.audit
      | select(.audit_type == "SESSION" and .class == "DDL" and ((.object_name // "") + (.statement // "") | contains($obj))) | .command' |
    grep -q 'CREATE TABLE'
}

@test "pgaudit: with pgaudit.log set, the operator preloads it, the instances roll, and a DDL statement is audited" {
  factory "Red Hat's image has no pgaudit (D.1)"
  kubectl -n "$NS" patch clusters.postgresql.cnpg.io "$C" --type=merge -p '{"spec":{"postgresql":{"parameters":{"pgaudit.log":"ddl"}}}}'
  eventually $((TIMEOUT * 8)) audit_preloaded
  sql "$(primary)" 'create extension if not exists pgaudit'
  sql "$(primary)" 'create table audited_ddl (x int)'
  eventually "$TIMEOUT" audited audited_ddl
}

# A recorded known gap (SA-10306), not a feature: an in-place major upgrade
# does not complete on Red Hat's image. CloudNativePG's upgrade job first
# copies the old installation out of the old image, finding it with pg_config
# (which the image does not ship) and copying its whole bindir, /usr/bin,
# which holds files UID 26 cannot read (chfn, chsh, unix_update; SA-10304).
# This case passes while that stays true and FAILS the day the upgrade gets
# past the copy, so we notice Red Hat's fix and can make in-place upgrades a
# feature. Last on purpose: it leaves the cluster mid-upgrade.
@test "known gap (SA-10306): an in-place major upgrade to the next major stops where CloudNativePG copies the old installation" {
  [ "$OPERAND" = redhat ] || skip "not applicable: the factory's image upgrades in place (the next case)"
  [ -n "$NEXT" ] || skip "not applicable: Red Hat ships no newer major of this image than $MAJOR"
  kubectl -n "$NS" patch clusters.postgresql.cnpg.io "$C" --type=merge -p "{\"spec\":{\"imageName\":\"$NEXT\"}}"
  eventually $((TIMEOUT * 4)) upgrade_copy_failed || { upgrade_state; false; }
  run upgrade_copy_error
  echo "the copy failed: $output"
  assert_output --regexp 'pg_config|permission denied'
  run pod_images
  refute_output --partial "$NEXT"
}

# A major between this one and the next (16 -> 17, where the case below goes
# 16 -> 18), on a cluster of one instance of its own.
step_on() { # <major>
  local pod
  healthy "$STEP" 1 || return 1
  pod=$(field "$STEP" '{.status.currentPrimary}')
  [ "$(sql "$pod" 'select current_setting($$server_version_num$$)::int / 10000')" = "$1" ]
}

@test "in-place major upgrade to the major in between: a cluster of one keeps its rows and its vector data" {
  factory "Red Hat's image cannot (the known gap above)"
  [ -n "$VIA" ] || skip "not applicable: no major between $MAJOR and the next one is built here"
  jq -n --arg name "$STEP" --arg pg "$IMAGE" '{
    apiVersion: "postgresql.cnpg.io/v1", kind: "Cluster", metadata: { name: $name },
    spec: { instances: 1, imageName: $pg, storage: { size: "1Gi" },
      inheritedMetadata: { labels: { "stakater.com/no-internet": "true" } } } }' |
    kubectl -n "$NS" apply -f -
  eventually $((TIMEOUT * 4)) step_on "$MAJOR" || { C=$STEP upgrade_state; false; }
  pod=$(field "$STEP" '{.status.currentPrimary}')
  sql "$pod" 'create extension vector; create table step (x int, v vector(3)); insert into step values (1, $$[1,2,3]$$), (2, $$[9,9,9]$$)'
  via_major=$(tag_version "$VIA")
  via_major=${via_major%%.*}
  kubectl -n "$NS" patch clusters.postgresql.cnpg.io "$STEP" --type=merge -p "{\"spec\":{\"imageName\":\"$VIA\"}}"
  eventually $((TIMEOUT * 8)) step_on "$via_major" || { C=$STEP upgrade_state; false; }
  pod=$(field "$STEP" '{.status.currentPrimary}')
  run sql "$pod" 'select count(*) from step'
  assert_output 2
  run sql "$pod" 'select x from step order by v <-> $$[1,2,4]$$ limit 1'
  assert_output 1
}

# Story D.2, the reason for the factory's image: the same change of
# imageName completes with our images. CloudNativePG copies the old
# installation (pg_config's bindir, pkglibdir and sharedir: /usr/pgsql-<old>
# only), runs pg_upgrade in a job with the new image, and starts the
# instances on the new major. Last: it leaves the cluster on the next major.
upgraded() { only_image "$NEXT" && [ "$(sql "$(primary)" 'select current_setting($$server_version_num$$)::int / 10000')" = "$1" ]; }

@test "in-place major upgrade to the next major: the cluster runs it with every row, the vector data and pgaudit" {
  factory "Red Hat's image cannot (the known gap above)"
  [ -n "$NEXT" ] || skip "not applicable: no newer major than $MAJOR is built here"
  next_major=$(tag_version "$NEXT")
  next_major=${next_major%%.*}
  kubectl -n "$NS" patch clusters.postgresql.cnpg.io "$C" --type=merge -p "{\"spec\":{\"imageName\":\"$NEXT\"}}"
  eventually $((TIMEOUT * 12)) upgraded "$next_major" || { upgrade_state; false; }
  run sql "$(primary)" 'select string_agg(x::text, $$,$$ order by x) from stack'
  assert_output "1,2,3,4,5,6"
  run nearest "$(primary)"
  assert_output 1
  run sql "$(primary)" 'show shared_preload_libraries'
  assert_output --partial pgaudit
  for r in $(replicas); do eventually "$TIMEOUT" count_on "$r" 6; done
}
