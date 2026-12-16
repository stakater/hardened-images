#!/usr/bin/env bats
# bats file_tags=stack
#
# One cluster's move from the community's PostgreSQL MAJOR (COMMUNITY, on its
# old or new Debian) to ours (OURS), on the same volumes; then, from 16, to our
# 18 in place (NEXT). The cases run in
# this order; each starts from what the last left. Three databases:
#   app  CloudNativePG's default, locale C: nothing about its sorting changes
#   en   en_US.UTF-8, and an ICU column: its text indexes must be rebuilt
#   sv   sv_SE.UTF-8, a locale our image does not have: it cannot be opened
# preflight.sql, which SCO runs on a real cluster, must say all of that
# beforehand, and say nothing where there is nothing to do.

setup_file() {
  export NS=${NS:?} TIMEOUT=${TIMEOUT:-90} MAJOR=${MAJOR:?} DEBIAN=${DEBIAN:?} COMMUNITY=${COMMUNITY:?} OURS=${OURS:?} NEXT=${NEXT:-}
  export C="swap-$MAJOR-$DEBIAN" ROWS=20000
}

teardown_file() {
  kubectl -n "$NS" delete clusters.postgresql.cnpg.io "$C" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../scripts/functional-lib.sh"
}

field() { kubectl -n "$NS" get clusters.postgresql.cnpg.io "$C" -o jsonpath="$1" 2>/dev/null || true; }
healthy() { [ "$(field '{.status.phase}/{.status.readyInstances}')" = "Cluster in healthy state/2" ]; }
primary() { field '{.status.currentPrimary}'; }
pods() { kubectl -n "$NS" get pods -l "cnpg.io/cluster=$C,cnpg.io/podRole=instance" -o name | sed 's#^pod/##'; }
# psql on a pod, as the superuser: <pod> <database> <sql>; errors are shown.
on() { kubectl -n "$NS" exec "$1" -c postgres -- psql -X -U postgres -d "$2" -v ON_ERROR_STOP=1 -tAc "$3"; }
sql() { on "$(primary)" "$1" "$2" 2>/dev/null; }
preflight() { kubectl -n "$NS" exec -i "$(primary)" -c postgres -- psql -X -U postgres -d "$1" -v ON_ERROR_STOP=1 -At <"$BATS_TEST_DIRNAME/preflight.sql"; }
only_image() {
  [ "$(kubectl -n "$NS" get pods -l "cnpg.io/cluster=$C,cnpg.io/podRole=instance" \
    -o jsonpath='{range .items[*]}{.spec.containers[?(@.name=="postgres")].image}{"\n"}{end}' | sort -u)" = "$1" ] && healthy
}
major() { [ "$(sql postgres "select current_setting('server_version_num')::int / 10000")" = "$1" ]; }
moved_to() { only_image "$1" && major "$2"; }
set_image() { kubectl -n "$NS" patch clusters.postgresql.cnpg.io "$C" --type=merge -p "{\"spec\":{\"imageName\":\"$1\"}}"; }
state() {
  field '{.status.phase}: {.status.phaseReason}'
  echo
  kubectl -n "$NS" get pods -l "cnpg.io/cluster=$C" -o wide
  for p in $(kubectl -n "$NS" get pods -l "cnpg.io/cluster=$C" -o name); do
    echo "--- $p"
    kubectl -n "$NS" logs "$p" --all-containers --tail=15 2>&1 | cut -c1-400
  done
}
# The rows as this server sorts and reads them, not through any index on text.
digest() { sql "$1" "select md5(string_agg(id || w || icu || v::text, ',' order by id)) from words"; }
# Every btree index of the table is in order, and holds every row. An error,
# not a warning, fails it.
indexes_sound() { # <database>
  sql "$1" "select count(bt_index_check(indexrelid, true)) from pg_index where indrelid = 'words'::regclass and indexrelid <> 'words_v'::regclass"
}

@test "the community's image runs a cluster of two with every extension it offers, and text in three locales" {
  jq -n --arg c "$C" --arg pg "$COMMUNITY" '{
    apiVersion: "postgresql.cnpg.io/v1", kind: "Cluster", metadata: { name: $c },
    spec: { instances: 2, imageName: $pg, storage: { size: "1Gi" }, 
      postgresql: { parameters: { "pgaudit.log": "ddl", "pg_stat_statements.track": "all" } } } }' |
    kubectl -n "$NS" apply -f -
  eventually $((TIMEOUT * 6)) only_image "$COMMUNITY" || { state; false; }
  sql postgres "create database en template template0 locale 'en_US.UTF-8'"
  sql postgres "create database sv template template0 locale 'sv_SE.UTF-8'"
  for db in app en; do
    sql "$db" "do \$\$ declare e text; begin for e in select name from pg_available_extensions loop
      execute format('create extension if not exists %I cascade', e); end loop; end \$\$"
    run sql "$db" "select count(*) from pg_available_extensions where installed_version is null"
    assert_output 0
    sql "$db" "create table words (id int primary key, w text, icu text collate \"en-x-icu\", v vector(3));
      insert into words select i, x, x, format('[%s,%s,%s]', i % 7, i % 11, i % 13)::vector from (
        select i, substr(md5(i::text), 1, 3) || chr(32 + i % 90) || chr(192 + i % 400) || i as x from generate_series(1, $ROWS) i) s;
      create index words_w on words (w); create index words_icu on words (icu);
      create index words_v on words using hnsw (v vector_l2_ops)"
  done
  digest app >"$BATS_FILE_TMPDIR/app"
  digest en >"$BATS_FILE_TMPDIR/en"
  [ -s "$BATS_FILE_TMPDIR/app" ] && [ -s "$BATS_FILE_TMPDIR/en" ]
}

@test "preflight: names the database that would not open, the indexes to rebuild and, on 16, the extensions 17 removed" {
  run preflight en
  assert_success
  assert_line --partial "blocker|database sv (sv_SE.UTF-8, sv_SE.UTF-8)|"
  assert_line --partial 'reindex|index words_w (pg_catalog."default")|'
  assert_line --partial 'reindex|index words_icu (pg_catalog."en-x-icu")|'
  if [ "$MAJOR" = 16 ]; then
    assert_line --partial "upgrade|extension adminpack|"
    assert_line --partial "upgrade|extension old_snapshot|"
  else
    refute_line --partial "upgrade|"
  fi
  assert_equal "$(grep -c '^blocker' <<<"$output")" 1
}

@test "preflight: in a database sorted by C, only the ICU index is to be rebuilt" {
  run preflight app
  assert_success
  refute_line --partial "index words_w "
  assert_line --partial 'reindex|index words_icu (pg_catalog."en-x-icu")|'
}

@test "preflight control: an unknown extension, a missing locale's column and a range partition are blockers" {
  # In a transaction that is rolled back: the cluster under test stays as it is.
  {
    echo "begin; create collation swedish (provider = libc, locale = 'sv_SE.UTF-8');"
    echo "create table named (n text collate swedish); create table parts (k text) partition by range (k);"
    echo "update pg_extension set extname = 'postgis' where extname = 'xml2';"
    cat "$BATS_TEST_DIRNAME/preflight.sql"
    echo "rollback;"
  } >"$BATS_TEST_TMPDIR/control.sql"
  run kubectl -n "$NS" exec -i "$(primary)" -c postgres -- psql -X -U postgres -d en -v ON_ERROR_STOP=1 -qAt <"$BATS_TEST_TMPDIR/control.sql"
  assert_success
  assert_line --partial "blocker|extension postgis|"
  assert_line --partial "blocker|column named.n (public.swedish)|"
  assert_line --partial 'blocker|partitioned table parts (pg_catalog."default")|'
}

@test "the swap: the same cluster rolls to our image, both instances, with no bootstrap of new data" {
  before=$(sql postgres "select system_identifier from pg_control_system()")
  set_image "$OURS"
  eventually $((TIMEOUT * 6)) moved_to "$OURS" "$MAJOR" || { state; false; }
  run sql postgres "select system_identifier from pg_control_system()"
  assert_output "$before"
  run sql postgres "select version()"
  assert_output --partial "Red Hat"
}

@test "after the swap: every row reads the same, on the primary and on the replica" {
  for db in app en; do
    for p in $(pods); do
      run on "$p" "$db" "select count(*) from words"
      assert_line "$ROWS"
    done
    assert_equal "$(digest "$db")" "$(cat "$BATS_FILE_TMPDIR/$db")"
  done
}

@test "after the swap: the C database's text index is in order and needs no rebuild" {
  run sql app "select bt_index_check('words_w', true)"
  assert_success
  run sql app "select datcollversion is not distinct from pg_database_collation_actual_version(oid) from pg_database where datname = 'app'"
  assert_output t
}

@test "after the swap: preflight was right about the locale, the Swedish database does not open" {
  run on "$(primary)" sv "select 1"
  assert_failure
  assert_output --partial "database locale is incompatible with operating system"
}

@test "after the swap: preflight was right about the sorting, PostgreSQL reports another version, and a rebuild settles it" {
  run sql en "select datcollversion <> pg_database_collation_actual_version(oid) from pg_database where datname = 'en'"
  assert_output t
  for db in app en; do
    for i in words_w words_icu; do sql "$db" "reindex index concurrently $i"; done
    sql "$db" 'alter collation "en-x-icu" refresh version'
  done
  sql en "alter database en refresh collation version"
  run sql en "select datcollversion = pg_database_collation_actual_version(oid) from pg_database where datname = 'en'"
  assert_output t
  for db in app en; do
    run indexes_sound "$db"
    assert_success
    assert_output 3
  done
}

@test "after the swap: every extension works, and our image offers exactly those preflight.sql lists" {
  for db in app en; do
    run sql "$db" "select count(*) from pg_extension e left join pg_available_extensions a on a.name = e.extname where a.name is null"
    assert_output 0
    # The community's may be older or newer than ours (pgvector, pgaudit).
    sql "$db" "alter extension vector update; alter extension pgaudit update"
    run sql "$db" "select v <-> '[0,0,0]' from words order by v <-> '[0,0,0]' limit 1"
    assert_output 0
    run sql "$db" "select encode(digest('abc', 'sha256'), 'hex'), similarity('word', 'two words') > 0, 'a=>1'::hstore -> 'a'"
    assert_output "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad|t|1"
  done
  run sql postgres "show shared_preload_libraries"
  assert_output --partial pgaudit
  offered=$(sql postgres "select name from pg_available_extensions" | sort)
  listed=$(sql postgres "with $(sed -n '/^ours(name) AS (/,/^),/p' "$BATS_TEST_DIRNAME/preflight.sql" | sed '$s/),/)/') select name from ours" | sort)
  assert_equal "$listed" "$offered"
}

@test "then the next step: from 16, in place to our 18 with every row, sound indexes and its vectors; from 18, a failover" {
  if [ -z "$NEXT" ]; then
    # The newest major: what is left to show is that the swapped cluster
    # survives a failover, the old primary coming back as a replica.
    old=$(primary)
    kubectl -n "$NS" delete pod "$old" --wait=false
    moved() { [ "$(primary)" != "$old" ] && [ -n "$(primary)" ] && healthy; }
    eventually $((TIMEOUT * 4)) moved || { state; false; }
    for db in app en; do assert_equal "$(digest "$db")" "$(cat "$BATS_FILE_TMPDIR/$db")"; done
    return 0
  fi
  # What preflight said: these two are gone since 17, and pg_upgrade needs
  # every database to open.
  sql postgres "drop database sv"
  for db in app en; do sql "$db" "drop extension adminpack; drop extension old_snapshot"; done
  set_image "$NEXT"
  eventually $((TIMEOUT * 12)) moved_to "$NEXT" 18 || { state; false; }
  for db in app en; do
    assert_equal "$(digest "$db")" "$(cat "$BATS_FILE_TMPDIR/$db")"
    run indexes_sound "$db"
    assert_success
    assert_output 3
    run sql "$db" "select v <-> '[0,0,0]' from words order by v <-> '[0,0,0]' limit 1"
    assert_output 0
  done
}
