#!/usr/bin/env bats
# Functional test for MariaDB server (ADR-010, Jira SA-10539). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# after smoke/deploy.sh, in the same namespace.
#
# Proves the image does its job as a database server: each run starts its
# own server pod from TEST_IMAGE, through upstream's entrypoint
# (functional/mariadb.sh, mariadb_pod), and a client pod from the same image,
# both under restricted pod security with no route to the internet, so the
# smoke test's mutation (TEST_IMAGE replaced by one that does nothing) makes
# every case fail.
#   - the server is the line it was built as, initialised by the entrypoint
#     from MARIADB_ROOT_PASSWORD, with the time zone tables loaded; control:
#     a wrong password is refused;
#   - a client in another pod creates a database and a table, writes rows
#     and reads them back, over TLS (OpenSSL) with the server's certificate
#     verified: 10.11 has no TLS until it is given a certificate, so the
#     test gives it one from a throwaway CA (functional/mariadb.sh,
#     mariadb_tls) and the client that CA; control: the same client refuses
#     the server by an address its certificate does not name, and a query
#     of a table that does not exist fails;
#   - the data survives a restart of the server, and the entrypoint does not
#     initialise the data directory again;
#   - mariadb-dump and mariadb-backup (backup and prepare) work.
# Every pod and object carries a suffix unique to this run, so the test can
# run again in the same namespace (scripts/smoke-test.sh does, T.2).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
  RUN=$(date +%s)$RANDOM
  # A password for this throwaway server only; nothing outside the test uses it.
  export RUN POD=mariadb-$RUN CLIENT=mariadb-client-$RUN PW=functional-$RUN DB=shop_$RUN TLS=mariadb-tls-$RUN
  # shellcheck source=images/mariadb-10-11/functional/mariadb.sh
  . "$BATS_TEST_DIRNAME/mariadb.sh"
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  LINE=$(mariadb_line)
  export LINE
  # The server's certificate names the Service in front of it ($POD), the
  # name the client connects to.
  mariadb_tls "$NS" "$TLS" "mariadb-$RUN" "$POD"
  mariadb_pod "$NS" "$POD" "mariadb-$RUN" "$IMAGE" "$PW" "$TLS"
  mariadb_service "$NS" "$POD" "mariadb-$RUN"
  # The client is the image under test too: its mariadb program, started
  # with sleep instead of the entrypoint, with the test CA.
  mariadb_client_pod "$NS" "$CLIENT" "mariadb-$RUN" "$IMAGE" "$TLS"
  IP=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}')
  export IP
}

teardown_file() {
  # Wait until they are gone: the smoke test's mutation step replaces the
  # image in every pod still in the namespace.
  kubectl -n "$NS" delete pod,service,secret -l "stakater.com/functional=mariadb-$RUN" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || true
}

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=images/mariadb-10-11/functional/mariadb.sh
  . "$BATS_TEST_DIRNAME/mariadb.sh"
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# sql: as root over the server pod's socket. remote: as root from the client
# pod, over TCP to the server's Service, by the name its certificate carries,
# over TLS with the certificate verified against the test CA (10.11's client
# checks it only when asked: include/sslopt-vars.h,
# opt_ssl_verify_server_cert= 0). The password goes as an option, as for
# 11.4 and later (SA-10764), not in MYSQL_PWD. A throwaway password, in a
# throwaway pod. The client pod has an init container (the no-internet
# wait), so the exec names its container: kubectl would otherwise print which
# one it chose, into the output the cases compare.
sql() { mariadb_in "$NS" "$POD" "$PW" "$@"; }
remote_to() {
  kubectl -n "$NS" exec "$CLIENT" -c client -- mariadb -h "$1" -P 3306 -uroot --password="$PW" \
    --ssl-ca=/etc/mysql/ca/ca.crt --ssl-verify-server-cert -N -B -e "$2" ${3:+"$3"}
}
remote() { remote_to "$POD" "$@"; }
in_pod() { kubectl -n "$NS" exec "$POD" -c mariadb -- bash -c "$1"; }

@test "the server is MariaDB $LINE, initialised by the entrypoint from MARIADB_ROOT_PASSWORD with the time zone tables; control: a wrong password is refused" {
  run sql 'select version()'
  assert_success
  assert_output --regexp "^${LINE//./\\.}\.[0-9]+-MariaDB"
  run in_pod 'id -u'
  refute_output 0
  run sql "select convert_tz('2026-01-15 12:00:00', 'UTC', 'Europe/Stockholm')"
  assert_output '2026-01-15 13:00:00'
  run kubectl -n "$NS" exec "$POD" -c mariadb -- env MYSQL_PWD="wrong-$PW" mariadb -uroot -N -B -e 'select 1'
  assert_failure
  assert_output --partial 'Access denied'
}

@test "a client in another pod creates a database and a table, writes rows and reads them back, over TLS with OpenSSL" {
  remote "create database $DB; create table $DB.orders (id int primary key, item varchar(40), qty int) engine=InnoDB;
    insert into $DB.orders values (1, 'apple', 3), (2, 'pear', 5), (3, 'plum', 7)"
  run remote "select item, qty from $DB.orders where qty > 4 order by id"
  assert_success
  assert_output "pear	5
plum	7"
  run remote "select sum(qty) from $DB.orders"
  assert_output 15
  run remote "show session status like 'Ssl_cipher'"
  assert_output --regexp '^Ssl_cipher	.+'
  run sql 'select @@version_ssl_library'
  assert_output --partial OpenSSL
}

@test "control: the client refuses the server by an address its certificate does not name" {
  run remote_to "$IP" 'select 1'
  assert_failure
  assert_output --regexp 'SSL|TLS|[Cc]ertificate'
}

@test "control: a query of a table that does not exist fails" {
  run remote "select * from $DB.no_such_table"
  assert_failure
  assert_output --partial "doesn't exist"
}

@test "the data survives a restart of the server, and the entrypoint does not initialise the data directory again" {
  run sql "select count(*) from $DB.orders"
  assert_output 3
  before=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[0].restartCount}')
  # A clean shutdown: the server exits, and the pod starts the container
  # again on the same data directory.
  sql 'shutdown' || true
  eventually 120 bash -c "[ \"\$(kubectl -n '$NS' get pod '$POD' -o jsonpath='{.status.containerStatuses[0].restartCount}')\" -gt '$before' ]"
  kubectl -n "$NS" wait --for=condition=Ready "pod/$POD" --timeout=180s >/dev/null
  run sql "select group_concat(item order by id) from $DB.orders"
  assert_output 'apple,pear,plum'
  run kubectl -n "$NS" logs "$POD" -c mariadb
  # kubectl logs shows the running container: the second start. It found
  # the data directory and only checked whether an upgrade was needed.
  refute_output --partial 'Initializing database files'
  assert_output --partial 'MariaDB upgrade not required'
}

@test "mariadb-dump writes the table, and mariadb-backup backs up and prepares the data directory" {
  run kubectl -n "$NS" exec "$POD" -c mariadb -- env MYSQL_PWD="$PW" mariadb-dump -uroot "$DB" orders
  assert_success
  assert_output --partial 'CREATE TABLE `orders`'
  assert_output --partial "(2,'pear',5)"
  run in_pod "MYSQL_PWD='$PW' mariadb-backup --backup --user=root --target-dir=/tmp/backup-$RUN 2>&1 | tail -1 &&
    mariadb-backup --prepare --target-dir=/tmp/backup-$RUN 2>&1 | tail -1 &&
    test -f /tmp/backup-$RUN/$DB/orders.ibd && echo backed-up"
  assert_success
  assert_line 'backed-up'
  in_pod "rm -rf /tmp/backup-$RUN"
}
