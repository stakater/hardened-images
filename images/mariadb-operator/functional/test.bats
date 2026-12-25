#!/usr/bin/env bats
# Functional test for mariadb-operator (ADR-010), as SA-10533 asks: a MariaDB
# resource becomes Ready and accepts a connection; a Database and a User
# resource appear in it; and, the control, a User for a MariaDB that does not
# exist never becomes Ready. Run by scripts/smoke-test.sh, through
# functional/test.sh and scripts/bats.sh, once smoke/deploy.sh has the operator
# up in the namespace, which enforces restricted pod security.
#
# The server is the MariaDB image pinned in test-pins.env (MARIADB_IMAGE), given to
# the operator as RELATED_IMAGE_MARIADB; the factory's own MariaDB replaces it
# once it exists (SA-10534). Everything is checked in the server itself, not
# only in the resources' status: the database and the user exist there, the
# user signs in over the MariaDB's Service with its password, and a wrong
# password is refused. Deleting the resources drops them from the server
# (cleanupPolicy Delete), and deleting the MariaDB removes its pod.
#
# Names carry the run's time: the smoke test runs this file again in the same
# namespace, where the last run's objects may still be going away; and with
# the operator replaced by a stand-in, nothing an earlier run made may look
# Ready. bats runs the cases in this order; each starts from what the last
# left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export MARIADB=${MARIADB_IMAGE:?MARIADB_IMAGE must be set (test-pins.env)}
  export RUN_AS_USER=${TEST_RUN_AS_USER:-}
  run_id=$(date +%s)
  # DB is the database in the server; DBR the Database resource that makes
  # it (a resource name cannot hold "_").
  export MDB=mdb-$run_id DB=db_$run_id DBR=db-$run_id APP=app-$run_id GHOST=ghost-$run_id
  # The app user's password: a test fixture, made here, used only in this
  # namespace.
  export APP_PASSWORD=functional-$run_id
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

pods() { kubectl -n "$NS" get pods -l "app.kubernetes.io/instance=$MDB" -o name 2>/dev/null | sed 's#^pod/##'; }
no_pods() { [ -z "$(pods)" ]; }
ready() { # <kind> <name>: the resource's Ready condition is True
  [ "$(kubectl -n "$NS" get "$1" "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]
}
condition() { # <kind> <name>: its Ready condition, as status/message
  kubectl -n "$NS" get "$1" "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}/{.status.conditions[?(@.type=="Ready")].message}' 2>/dev/null
}
not_ready() { # <kind> <name>: the operator set its Ready condition to False
  [ "$(kubectl -n "$NS" get "$1" "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = False ]
}
gone() { ! kubectl -n "$NS" get "$1" "$2" >/dev/null 2>&1; }
# As root, in the server's own container, over its socket. The root password
# is in the container's environment; the operator generated it.
root_sql() {
  kubectl -n "$NS" exec "$MDB-0" -c mariadb -- sh -c "mariadb -uroot -p\"\$MARIADB_ROOT_PASSWORD\" -N -B -e \"$1\"" 2>&1
}
# As a client would: over the network, to the MariaDB's Service, with a
# password. From the server's pod, because it has the mariadb client. The
# server's certificate is the operator's own CA, which the client does not
# have: TLS is used, the certificate not verified.
as_user() { # <user> <password> <sql>
  kubectl -n "$NS" exec "$MDB-0" -c mariadb -- \
    mariadb -h "$MDB" -u "$1" "-p$2" --skip-ssl-verify-server-cert --connect-timeout=10 -N -B -e "$3" 2>&1
}
has_database() { [ "$(root_sql "SHOW DATABASES LIKE '$DB'")" = "$DB" ]; }
no_database() { [ -z "$(root_sql "SHOW DATABASES LIKE '$DB'")" ]; }
has_user() { [ "$(root_sql "SELECT COUNT(*) FROM mysql.user WHERE User='$APP'")" = 1 ]; }
no_user() { [ "$(root_sql "SELECT COUNT(*) FROM mysql.user WHERE User='$APP'")" = 0 ]; }

apply_mariadb() {
  # Restricted pod security where the cluster does not assign it: on
  # OpenShift the operator leaves the pod's security context to the SCC
  # (pkg/builder/securitycontext_builder.go) and ignores these. The label puts
  # the pod under the no-internet policy.
  jq -n --arg name "$MDB" --arg uid "$RUN_AS_USER" '{
    apiVersion: "k8s.mariadb.com/v1alpha1", kind: "MariaDB", metadata: { name: $name },
    spec: {
      storage: { ephemeral: true },
      podMetadata: { labels: { "stakater.com/no-internet": "true" } },
      podSecurityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)),
      securityContext: { allowPrivilegeEscalation: false, runAsNonRoot: true, capabilities: { drop: ["ALL"] } }
    } }' | kubectl -n "$NS" apply -f -
}
apply_sql_resources() {
  kubectl -n "$NS" create secret generic "$APP" --from-literal=password="$APP_PASSWORD" --dry-run=client -o json |
    kubectl -n "$NS" apply -f -
  jq -n --arg mdb "$MDB" --arg db "$DB" --arg dbr "$DBR" --arg app "$APP" '
    { apiVersion: "v1", kind: "List", items: [
      { apiVersion: "k8s.mariadb.com/v1alpha1", kind: "Database", metadata: { name: $dbr },
        spec: { mariaDbRef: { name: $mdb }, name: $db, cleanupPolicy: "Delete" } },
      { apiVersion: "k8s.mariadb.com/v1alpha1", kind: "User", metadata: { name: $app },
        spec: { mariaDbRef: { name: $mdb }, passwordSecretKeyRef: { name: $app, key: "password" },
                host: "%", cleanupPolicy: "Delete" } },
      { apiVersion: "k8s.mariadb.com/v1alpha1", kind: "Grant", metadata: { name: $app },
        spec: { mariaDbRef: { name: $mdb }, privileges: ["SELECT", "INSERT", "CREATE"], database: $db,
                table: "*", username: $app, host: "%", cleanupPolicy: "Delete" } } ] }' |
    kubectl -n "$NS" apply -f -
}

@test "control: no MariaDB pod before the MariaDB" {
  run pods
  assert_output ""
}

@test "a MariaDB becomes Ready on the pinned server, and accepts a connection" {
  apply_mariadb
  eventually $((TIMEOUT * 3)) ready mariadbs.k8s.mariadb.com "$MDB"
  run kubectl -n "$NS" get pod "$MDB-0" -o jsonpath='{.spec.containers[?(@.name=="mariadb")].image}'
  assert_output "$MARIADB"
  run root_sql "SELECT 6 * 7"
  assert_success
  assert_output 42
}

@test "a Database, a User and a Grant become Ready, and the database and the user exist in the server" {
  apply_sql_resources
  eventually $((TIMEOUT * 2)) ready databases.k8s.mariadb.com "$DBR"
  eventually $((TIMEOUT * 2)) ready users.k8s.mariadb.com "$APP"
  eventually $((TIMEOUT * 2)) ready grants.k8s.mariadb.com "$APP"
  run has_database
  assert_success
  run has_user
  assert_success
}

@test "the user signs in over the MariaDB's Service with its password, and writes to its database" {
  eventually "$TIMEOUT" as_user "$APP" "$APP_PASSWORD" "SELECT 1"
  run as_user "$APP" "$APP_PASSWORD" "CREATE TABLE $DB.functional (x INT); INSERT INTO $DB.functional VALUES (1); SELECT COUNT(*) FROM $DB.functional"
  assert_success
  assert_output 1
}

@test "control: a wrong password is refused" {
  run as_user "$APP" not-the-password "SELECT 1"
  assert_failure
  assert_output --partial "Access denied"
}

@test "control: a User for a MariaDB that does not exist never becomes Ready, and the operator says why" {
  jq -n --arg name "$GHOST" --arg app "$APP" '{
    apiVersion: "k8s.mariadb.com/v1alpha1", kind: "User", metadata: { name: $name },
    spec: { mariaDbRef: { name: ($name + "-missing") }, passwordSecretKeyRef: { name: $app, key: "password" }, host: "%" } }' |
    kubectl -n "$NS" apply -f -
  # The operator reports it: Ready False, naming what is missing. A stand-in
  # reports nothing.
  eventually "$TIMEOUT" not_ready users.k8s.mariadb.com "$GHOST"
  run condition users.k8s.mariadb.com "$GHOST"
  assert_output --partial "not found"
  # And it stays so: never Ready while the operator keeps reconciling it.
  sleep 15
  run ready users.k8s.mariadb.com "$GHOST"
  assert_failure
  kubectl -n "$NS" delete users.k8s.mariadb.com "$GHOST" --wait=false
}

@test "deleting the Grant, the User and the Database drops them from the server" {
  kubectl -n "$NS" delete grants.k8s.mariadb.com "$APP" --wait=false
  kubectl -n "$NS" delete users.k8s.mariadb.com "$APP" --wait=false
  kubectl -n "$NS" delete databases.k8s.mariadb.com "$DBR" --wait=false
  eventually "$TIMEOUT" gone users.k8s.mariadb.com "$APP"
  eventually "$TIMEOUT" gone databases.k8s.mariadb.com "$DBR"
  eventually "$TIMEOUT" no_user
  eventually "$TIMEOUT" no_database
  kubectl -n "$NS" delete secret "$APP" --ignore-not-found
}

@test "deleting the MariaDB removes its pod" {
  kubectl -n "$NS" delete mariadbs.k8s.mariadb.com "$MDB" --wait=false
  eventually "$TIMEOUT" no_pods
}
