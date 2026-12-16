#!/usr/bin/env bats
# Functional test for PgBouncer (ADR-010, Jira SA-10382). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, after
# smoke/deploy.sh, in the same namespace: PgBouncer, the image under test, in
# front of our PostgreSQL, which also runs the clients (it has psql).
#
#   - a query through it is run by the server behind it, as the client's user;
#   - it pools: 20 clients at once share its two server connections; control:
#     the same 20, straight to PostgreSQL, get 20;
#   - it refuses a wrong password, and a database it was not given;
#   - its admin console shows the pool to an admin, and to nobody else;
#   - it found the server by its Service's name, with c-ares.
# TLS and the operator's side are covered where CloudNativePG runs it
# (images/cloudnative-pg/functional/test.bats). Nothing here is left behind, so
# the test can run again in the same namespace.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

in_client() { kubectl -n "$NS" exec backend -c backend -- env PGPASSWORD="$1" PGCONNECT_TIMEOUT=10 bash -c "$2" 2>&1; }
bouncer() { in_client "$1" "psql -X -h pgbouncer -p 6432 -U '$2' -d '$3' -tAc \"$4\""; }
# How many server processes answer 20 clients at once: <host> <port> <database>
servers() {
  in_client stack-test-only "for i in \$(seq 20); do
      psql -X -h $1 -p $2 -U app -d $3 -tAc 'select pg_backend_pid() from pg_sleep(0.5)' &
    done | sort -u | grep -c '^[0-9]*\$'"
}

@test "a query through PgBouncer is answered by the server behind it, as the client's user" {
  run bouncer stack-test-only app app "select current_user, inet_server_port(), current_database()"
  assert_success
  assert_output "app|5432|postgres"
}

@test "twenty clients at once share PgBouncer's two server connections; control: without it they get twenty" {
  run servers backend 5432 postgres
  assert_output 20
  run servers pgbouncer 6432 app
  assert_output --regexp '^[12]$'
}

@test "a wrong password is refused, and so is a database PgBouncer was not given" {
  run bouncer not-the-password app app "select 1"
  assert_failure
  assert_output --partial "authentication failed"
  run bouncer stack-test-only app postgres "select 1"
  assert_failure
  assert_output --partial "no such database"
}

@test "the admin console shows the app's pool to an admin; control: the app's user is refused" {
  bouncer stack-test-only app app "select 1"
  run bouncer stack-test-only-admin admin pgbouncer "show pools"
  assert_success
  assert_line --regexp '^app\|app\|'
  run bouncer stack-test-only app pgbouncer "show pools"
  assert_failure
}

@test "PgBouncer found the server by its Service's name, with c-ares" {
  run bouncer stack-test-only-admin admin pgbouncer "show dns_hosts"
  assert_success
  assert_line --regexp '^backend\|[0-9]+\|[0-9.:]+'
  run kubectl -n "$NS" logs pgbouncer -c pgbouncer
  assert_output --partial "adns: c-ares"
}
