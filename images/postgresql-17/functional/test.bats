#!/usr/bin/env bats
# Functional test for PostgreSQL with pgvector and pgaudit (ADR-010, story
# D.2). Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, after smoke/deploy.sh, in the same namespace.
#
# Proves the image does its job as CloudNativePG's operand: each run starts
# its own pod from TEST_IMAGE (scripts/functional-lib.sh, postgres_pod:
# initdb, then the server with pgaudit and pg_stat_statements preloaded),
# under restricted pod security with no route to the internet, so the smoke
# test's mutation (TEST_IMAGE replaced by one that does nothing) makes every
# case fail.
#   - pg_config reports PostgreSQL's own directories, under /usr/pgsql-<major>,
#     and a copy of the installation elsewhere runs with its own libraries
#     (what CloudNativePG's in-place upgrade does with the old image);
#   - pgvector: a nearest-neighbour query returns the expected row, with and
#     without an HNSW index;
#   - pgaudit: a DDL statement is logged as AUDIT: SESSION; control: with
#     pgaudit.log = ddl, a plain SELECT is not;
#   - pg_stat_statements records a query; contrib (pgcrypto) works;
#   - built with ICU, LZ4 and Zstandard.
# Every pod and object carries a suffix unique to this run, so the test can
# run again in the same namespace (scripts/smoke-test.sh does, T.2).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
  RUN=$(date +%s)$RANDOM
  MAJOR=$(basename "$(dirname "$BATS_TEST_DIRNAME")")
  export RUN POD=postgres-$RUN MAJOR=${MAJOR#postgresql-}
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  postgres_pod "$NS" "$POD" "postgres-$RUN" "$IMAGE"
}

teardown_file() {
  # Wait until it is gone: the smoke test's mutation step replaces the image
  # in every pod still in the namespace.
  kubectl -n "$NS" delete pod -l "stakater.com/functional=postgres-$RUN" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || true
}

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

sql() { psql_in "$NS" "$POD" "$1"; }
in_pod() { kubectl -n "$NS" exec "$POD" -c postgres -- bash -c "$1"; }

@test "the server is the major it was built as, and pg_config reports PostgreSQL's own directories under /usr/pgsql-$MAJOR" {
  run sql 'select current_setting($$server_version_num$$)::int / 10000'
  assert_output "$MAJOR"
  run in_pod 'pg_config --bindir --pkglibdir --sharedir'
  assert_output "/usr/pgsql-$MAJOR/bin
/usr/pgsql-$MAJOR/lib
/usr/pgsql-$MAJOR/share"
}

@test "a copy of the installation elsewhere (CloudNativePG's upgrade copy) runs with its own libraries" {
  run in_pod "rm -rf /tmp/copy && mkdir -p /tmp/copy/usr && cp -a /usr/pgsql-$MAJOR /tmp/copy/usr/ &&
    /lib64/ld-linux-x86-64.so.2 --list /tmp/copy/usr/pgsql-$MAJOR/bin/psql | grep libpq &&
    /tmp/copy/usr/pgsql-$MAJOR/bin/postgres --version && /tmp/copy/usr/pgsql-$MAJOR/bin/pg_ctl --version"
  assert_success
  assert_line --partial "/tmp/copy/usr/pgsql-$MAJOR/bin/../lib/libpq.so.5"
  assert_line --partial "postgres (PostgreSQL) $MAJOR."
  in_pod 'rm -rf /tmp/copy'
}

@test "pgvector: the nearest neighbour of a query vector is the expected row, with and without an HNSW index" {
  sql "create extension if not exists vector; create table items_$RUN (id int, embedding vector(3));
       insert into items_$RUN values (1, '[1,2,3]'), (2, '[4,5,6]'), (3, '[0,0,1]')"
  run sql "select id from items_$RUN order by embedding <-> '[3,1,2]' limit 1"
  assert_output 1
  run sql "select id from items_$RUN order by embedding <-> '[4,4,7]' limit 1"
  assert_output 2
  sql "create index on items_$RUN using hnsw (embedding vector_l2_ops)"
  # psql prints SET for the first statement, then the row.
  run sql "set enable_seqscan = off; select id from items_$RUN order by embedding <-> '[0,1,1]' limit 1"
  assert_output "SET
3"
}

@test "pgaudit: a DDL statement is logged as AUDIT: SESSION; control: a plain SELECT is not" {
  run sql 'show shared_preload_libraries'
  assert_output --partial pgaudit
  sql 'create extension if not exists pgaudit'
  sql "create table audited_$RUN (x int)"
  sql "select 4242$RUN as not_audited"
  eventually 30 bash -c "kubectl -n '$NS' logs '$POD' -c postgres | grep -q 'AUDIT: SESSION,.*DDL,CREATE TABLE,.*audited_$RUN'"
  run kubectl -n "$NS" logs "$POD" -c postgres
  refute_output --partial "4242$RUN"
}

@test "pg_stat_statements records a query, and contrib (pgcrypto) answers" {
  sql 'create extension if not exists pg_stat_statements'
  # A query of its own table: pg_stat_statements groups statements by their
  # normalised shape, which ignores column aliases, so 'select <constant> as
  # marked' would be counted under the pgaudit case's 'select $1 as
  # not_audited' and its text never stored (seen in CI run 49515868883).
  sql "create table marked_$RUN (x int); select count(*) from marked_$RUN"
  run sql "select calls from pg_stat_statements where query = 'select count(*) from marked_$RUN'"
  assert_output 1
  sql 'create extension if not exists pgcrypto'
  run sql "select encode(digest('abc', 'sha256'), 'hex')"
  assert_output ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
}

@test "built with ICU, LZ4 and Zstandard" {
  run sql "select count(*) > 0 from pg_collation where collprovider = 'i'"
  assert_output t
  sql "create table compressed_$RUN (x text compression lz4)"
  run sql "select attcompression from pg_attribute where attrelid = 'compressed_$RUN'::regclass and attname = 'x'"
  assert_output l
  run sql 'set wal_compression = zstd; show wal_compression'
  assert_output "SET
zstd"
}
