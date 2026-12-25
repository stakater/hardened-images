#!/usr/bin/env bats
# Functional test for the Prometheus MySQL server exporter (ADR-010). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# the image is up as pod "smoke", started with --mysqld.address=mariadb:3306,
# --mysqld.username=exporter and MYSQLD_EXPORTER_PASSWORD (image.yaml smoke).
#
# Starts a MariaDB in the namespace (Docker's official image, MARIADB_IMAGE
# in test-pins.env: a test fixture, never shipped, until the factory's own
# MariaDB exists, SA-10534), gives it the exporter's user, and proves the
# exporter's jobs, from a client pod in the same namespace:
#   - /metrics reads the server it was given: mysql_up 1, and the version the
#     server itself reports;
#   - a global status counter (Com_insert) is the server's own: after a
#     client inserts rows, the exporter reports what SHOW GLOBAL STATUS says;
#   - /probe?target=<address> reads the server it is asked to.
# Controls: with the server refusing the exporter's password, mysql_up is 0
# (and 1 again once the password is back); asked to probe an address with no
# server behind it (a Service with no endpoints), mysql_up is 0.
# bats runs the cases in this order; each starts from what the last left.
# A second run in the same namespace finds the MariaDB already there, resets
# the exporter's password, and compares counters only with the server's own.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  # The exporter's password, as image.yaml smoke.env gives it; the root
  # password is this fixture's own. Both live only in the test namespace.
  export EXPORTER_PASSWORD=functional-test-only
  local mariadb=${MARIADB_IMAGE:?MARIADB_IMAGE must be set (test-pins.env)}
  local uid=${TEST_RUN_AS_USER:-}
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  # MariaDB, under the same restricted settings as the image under test: the
  # paths it writes are emptyDirs. A Service for it, and one with no pod
  # behind it for the control.
  jq -n --arg image "$mariadb" --arg uid "$uid" '{
    apiVersion: "v1", kind: "List", items: [
      { apiVersion: "v1", kind: "Pod",
        metadata: { name: "mariadb", labels: { app: "mariadb" } },
        spec: {
          automountServiceAccountToken: false,
          securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
            + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
          containers: [ {
            name: "mariadb", image: $image,
            env: [ { name: "MARIADB_ROOT_PASSWORD", value: "functional-test-root" } ],
            ports: [ { containerPort: 3306 } ],
            readinessProbe: { tcpSocket: { port: 3306 }, periodSeconds: 2 },
            volumeMounts: [
              { name: "data", mountPath: "/var/lib/mysql" },
              { name: "run", mountPath: "/run/mysqld" },
              { name: "tmp", mountPath: "/tmp" } ],
            securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
          } ],
          volumes: [ { name: "data", emptyDir: {} }, { name: "run", emptyDir: {} }, { name: "tmp", emptyDir: {} } ]
        } },
      { apiVersion: "v1", kind: "Service", metadata: { name: "mariadb" },
        spec: { selector: { app: "mariadb" }, ports: [ { port: 3306, targetPort: 3306 } ] } },
      { apiVersion: "v1", kind: "Service", metadata: { name: "mariadb-absent" },
        spec: { selector: { app: "no-such-mariadb" }, ports: [ { port: 3306, targetPort: 3306 } ] } }
    ] }' | kubectl -n "$NS" apply -f - >/dev/null
  # The first start initialises the database before it listens: longer than
  # the image under test needs, whatever TEST_TIMEOUT says.
  kubectl -n "$NS" wait --for=condition=Ready pod/mariadb --timeout=300s >/dev/null
  # The exporter's user, with the grants upstream's README asks for. The
  # password is set again on every run: a run that stopped inside the control
  # below may have left it changed.
  root_sql "CREATE USER IF NOT EXISTS 'exporter'@'%' IDENTIFIED BY '$EXPORTER_PASSWORD';
    ALTER USER 'exporter'@'%' IDENTIFIED BY '$EXPORTER_PASSWORD';
    GRANT PROCESS, REPLICATION CLIENT, SELECT ON *.* TO 'exporter'@'%';
    CREATE DATABASE IF NOT EXISTS functional;
    CREATE TABLE IF NOT EXISTS functional.rows (n INT);" >/dev/null
  client_pod "$NS" mariadb-client "$uid"
  BASE="http://$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}'):9104"
  export BASE
}

teardown_file() {
  # Leave the exporter's password as the next run expects it.
  root_sql "ALTER USER 'exporter'@'%' IDENTIFIED BY '$EXPORTER_PASSWORD';" >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pod mariadb-client --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

# SQL as root, in the server's own pod (it has the mariadb client).
root_sql() {
  kubectl -n "$NS" exec mariadb -c mariadb -- \
    mariadb -uroot -pfunctional-test-root -N -B -e "$1"
}
# What the exporter answers, fetched from the client pod.
metrics() { kubectl -n "$NS" exec mariadb-client -c client -- curl -sf -m 20 "$BASE$1"; }
# value <path> <series>: the value of one series, empty if it is not there.
value() { { metrics "$1" || true; } | awk -v s="$2" '$1 == s { print $2 }'; }
# until_value <path> <series> <want>: the series reaches the value within 30s.
until_value() {
  local tries=0 got
  while [ "$tries" -lt 15 ]; do
    got=$(value "$1" "$2")
    [ "$got" = "$3" ] && return 0
    tries=$((tries + 1))
    sleep 2
  done
  echo "$2 at $1 is '$got', not $3"
  return 1
}

@test "/metrics reads the server it was given: up, and the version the server reports" {
  run value /metrics mysql_up
  assert_output "1"
  local version
  version=$(root_sql "SELECT VERSION()")
  [ -n "$version" ] || fail "the server reported no version"
  run metrics /metrics
  assert_output --partial "version=\"$version\""
  assert_output --regexp 'mysql_version_info\{[^}]*\} 1'
}

@test "a global status counter is the server's own: Com_insert after a client inserts rows" {
  root_sql "INSERT INTO functional.rows VALUES (1), (2); INSERT INTO functional.rows VALUES (3); INSERT INTO functional.rows VALUES (4);" >/dev/null
  local want
  want=$(root_sql "SHOW GLOBAL STATUS LIKE 'Com_insert'" | awk '{ print $2 }')
  awk -v a="$want" 'BEGIN { exit !(a >= 3) }' || fail "the server counts fewer than 3 inserts: '$want'"
  # Nothing else inserts: the exporter must report exactly the server's count.
  run value /metrics 'mysql_global_status_commands_total{command="insert"}'
  assert_output "$want"
}

@test "/probe reads the server it is asked to" {
  run value "/probe?target=mariadb:3306" mysql_up
  assert_output "1"
  run metrics "/probe?target=mariadb:3306"
  assert_output --partial 'mysql_global_status_commands_total{command="insert"}'
}

@test "control: an address with no server behind it is reported down" {
  run value "/probe?target=mariadb-absent:3306" mysql_up
  assert_output "0"
}

@test "control: with the server refusing the exporter's password, it reports mysql_up 0" {
  root_sql "ALTER USER 'exporter'@'%' IDENTIFIED BY 'not-the-exporters-password';" >/dev/null
  run until_value /metrics mysql_up 0
  assert_success
  run value /metrics 'mysql_global_status_commands_total{command="insert"}'
  assert_output ""
  # The password back: the same exporter, unchanged, is up again.
  root_sql "ALTER USER 'exporter'@'%' IDENTIFIED BY '$EXPORTER_PASSWORD';" >/dev/null
  run until_value /metrics mysql_up 1
  assert_success
}
