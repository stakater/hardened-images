#!/usr/bin/env bats
# Functional test for the CloudNativePG operator (ADR-010), in bats: the
# harness spike of story T.2 (SA-9844). Same scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has the operator up in the namespace, which enforces
# restricted pod security.
#
# Controls: no PostgreSQL pod exists before the Cluster does, the refused
# Cluster creates nothing, and the standby is checked to be a standby.
#
# The Pooler cases: the operator starts PgBouncer for a Pooler, from an image
# it is given: our own published build (PGBOUNCER_IMAGE in test-pins.env; ADR-012
# rule 19). They fail when that
# image is not a PgBouncer the operator can run: its pod never becomes ready.
# Controls: PgBouncer has no pool for the app user before a client came
# through it, and it refuses a wrong password.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export PG=${POSTGRESQL_IMAGE:?POSTGRESQL_IMAGE must be set (tools.env)}
  export PGBOUNCER=${PGBOUNCER_IMAGE:?PGBOUNCER_IMAGE must be set (test-pins.env)}
  # A name per run: the smoke test runs this file again in the same namespace,
  # where the last run's Deployment and Service may still be going away.
  POOLER=pooler-$(date +%s)
  export POOLER
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

instances() { kubectl -n "$NS" get pods -l cnpg.io/cluster=pg,cnpg.io/podRole=instance -o name 2>/dev/null | sed 's#^pod/##'; }
field() { kubectl -n "$NS" get clusters.postgresql.cnpg.io pg -o jsonpath="$1" 2>/dev/null || true; }
# One statement in an instance's pod. Every step has a deadline, and its errors
# are kept, not thrown away: kubectl exec has none of its own, and on OpenShift
# a stopped re-test (run 50738201685, issue #590) passed the first run and
# then sat silent until the run's time limit; an exec into a PostgreSQL pod
# that had just started sat silent for ten minutes the day before
# (plugin-barman-cloud, issue #546). A hung exec is stopped and, inside
# eventually, asked again.
sql() {
  bounded 60 kubectl -n "$NS" exec "$1" -c postgres -- \
    psql -X -tAc "$2" "dbname=app connect_timeout=10 options='-c statement_timeout=30s'"
}
healthy() { [ "$(field '{.status.phase}')/$(field '{.status.readyInstances}')" = "Cluster in healthy state/2" ]; }
primary() { field '{.status.currentPrimary}'; }
standby() { instances | grep -vx "$(primary)" | head -n 1; }
rw_target() {
  kubectl -n "$NS" get endpointslices -l kubernetes.io/service-name=pg-rw -o json |
    jq -r '[.items[].endpoints[]? | select(.conditions.ready) | .targetRef.name] | unique | join(",")'
}
# Conditions for eventually: functions, so each try asks the cluster again.
is_primary() { [ "$(primary)" = "$1" ]; }
standby_rows() { [ "$(sql "$(standby)" 'select count(*) from functional')" = "$1" ]; }
rejoined() { [ "$(sql "$1" 'select count(*) || pg_is_in_recovery()::text from functional')" = 2true ]; }
no_instances() { [ -z "$(instances)" ]; }
# Red Hat's image runs PostgreSQL as user 999, not the 26 the operator assumes.
apply_cluster() { # <name> <extra spec as JSON>
  jq -n --arg name "$1" --arg pg "$PG" --argjson extra "$2" '{
    apiVersion: "postgresql.cnpg.io/v1", kind: "Cluster", metadata: { name: $name },
    spec: ({ instances: 2, imageName: $pg, postgresUID: 999, postgresGID: 999,
             storage: { size: "1Gi" }, bootstrap: { initdb: { database: "app", owner: "app" } } } + $extra) }' |
    kubectl -n "$NS" apply -f -
}

# No fixed UID: on kind the operator sets its own (998), on OpenShift it leaves
# it to restricted-v2. The label puts the pod under the no-internet policy.
apply_pooler() {
  jq -n --arg name "$POOLER" --arg image "$PGBOUNCER" '{
    apiVersion: "postgresql.cnpg.io/v1", kind: "Pooler", metadata: { name: $name },
    spec: { cluster: { name: "pg" }, instances: 1, type: "rw",
            pgbouncer: { poolMode: "session", image: $image },
            template: { metadata: { labels: { "stakater.com/no-internet": "true" } }, spec: { containers: [] } } } }' |
    kubectl -n "$NS" apply -f -
}
pooler_pods() { kubectl -n "$NS" get pods -l "cnpg.io/poolerName=$POOLER" -o name 2>/dev/null | sed 's#^pod/##'; }
pooler_ready() { [ "$(kubectl -n "$NS" get deployment "$POOLER" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 1 ]; }
no_pooler_pods() { [ -z "$(pooler_pods)" ]; }
app_password() { kubectl -n "$NS" get secret pg-app -o json | jq -r '.data.password | @base64d'; }
# As a client would: over the network, to the Pooler's Service, with a
# password. From the primary's pod, because it has psql. The password is in
# the connection string: a hardened image need not have env(1).
through_pooler() { # <password> <sql>
  bounded 60 kubectl -n "$NS" exec "$(primary)" -c postgres -- \
    psql -X "host=$POOLER port=5432 dbname=app user=app password=$1 connect_timeout=10" -tAc "$2" 2>&1
}
# PgBouncer's own count of its pools, as the operator's exporter in the
# Pooler's pod reports it: the lines for database app, user app.
app_pool() {
  kubectl get --request-timeout=30s --raw "/api/v1/namespaces/$NS/pods/$(pooler_pods | head -n 1):9127/proxy/metrics" |
    grep '^cnpg_pgbouncer_pools_' | grep 'database="app"' | grep 'user="app"'
}

@test "control: no PostgreSQL pod before the Cluster" {
  run instances
  assert_output ""
}

@test "the webhook refuses a Cluster that sets a parameter the operator owns, and nothing is created" {
  run apply_cluster refused '{"postgresql":{"parameters":{"port":"5433"}}}'
  assert_failure
  assert_output --partial "Can't set fixed configuration parameter"
  run kubectl -n "$NS" get clusters.postgresql.cnpg.io refused
  assert_failure
}

@test "two instances on Red Hat's PostgreSQL: a primary and a standby, both bootstrapped by the image under test; pg-rw points at the primary" {
  apply_cluster pg '{}'
  eventually $((TIMEOUT * 4)) healthy
  for p in $(instances); do
    run kubectl -n "$NS" get pod "$p" -o jsonpath='{.spec.initContainers[?(@.name=="bootstrap-controller")].image}'
    assert_output "$IMAGE"
  done
  run sql "$(standby)" 'select pg_is_in_recovery()'
  assert_output t
  run rw_target
  assert_output "$(primary)"
}

@test "a row written on the primary reaches the standby" {
  sql "$(primary)" 'create table functional (x int); insert into functional values (1)'
  eventually "$TIMEOUT" standby_rows 1
  run sql "$(standby)" 'select count(*) from functional'
  assert_output 1
}

@test "failover: deleting the primary's pod promotes the standby, moves pg-rw to it, it takes a write, and the old primary rejoins as its standby" {
  old=$(primary) new=$(standby)
  kubectl -n "$NS" delete pod "$old" --wait=false
  eventually "$TIMEOUT" is_primary "$new"
  # Asked again until it takes it, so written to be taken once: an attempt
  # stopped by its deadline may still have committed.
  eventually "$TIMEOUT" sql "$new" 'insert into functional select 2 where not exists (select from functional where x = 2)'
  eventually $((TIMEOUT * 4)) healthy
  run rw_target
  assert_output "$new"
  eventually "$TIMEOUT" rejoined "$old"
}

@test "a Pooler runs our PgBouncer, and it has no pool for the app user before a client came (control)" {
  apply_pooler
  eventually $((TIMEOUT * 2)) pooler_ready
  run kubectl -n "$NS" get pod "$(pooler_pods | head -n 1)" -o jsonpath='{.spec.containers[?(@.name=="pgbouncer")].image}'
  assert_output "$PGBOUNCER"
  run kubectl get --request-timeout=30s --raw "/api/v1/namespaces/$NS/pods/$(pooler_pods | head -n 1):9127/proxy/metrics"
  assert_success
  assert_output --partial cnpg_pgbouncer_
  run app_pool
  assert_output ""
}

@test "a query through the Pooler's Service reaches the primary, and PgBouncer then counts a pool for the app user" {
  eventually "$TIMEOUT" through_pooler "$(app_password)" 'select 1'
  run through_pooler "$(app_password)" 'select current_user || pg_is_in_recovery()::text'
  assert_output appfalse
  eventually "$TIMEOUT" app_pool
}

@test "control: the Pooler refuses a wrong password" {
  run through_pooler not-the-password 'select 1'
  assert_failure
  assert_output --partial "authentication failed"
}

@test "deleting the Pooler removes its pod" {
  kubectl -n "$NS" delete poolers.postgresql.cnpg.io "$POOLER" --wait=false
  eventually "$TIMEOUT" no_pooler_pods
}

@test "deleting the Cluster removes its pods" {
  kubectl -n "$NS" delete clusters.postgresql.cnpg.io pg --wait=false
  eventually "$TIMEOUT" no_instances
}
