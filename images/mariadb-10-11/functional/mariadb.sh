#!/usr/bin/env bash
# Helpers for this image's smoke deploy and functional test (sourced by
# smoke/deploy.sh and functional/test.bats). Kept in the image's own
# directory so a change here tests this image only; the other MariaDB lines
# (SA-10536 to SA-10539) copy it with the rest of the directory.

# mariadb_line: the line this directory builds, from its name
# (images/mariadb-10-11 -> 10.11).
mariadb_line() {
  local dir
  dir=$(basename "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)")
  dir=${dir#mariadb-}
  echo "${dir//-/.}"
}

# mariadb_pod <namespace> <pod> <label> <image> <root password> [TLS secret]
# Start MariaDB as one pod under restricted pod security (the test's UID or
# the cluster's, in group 0; read-only root filesystem; no capabilities; no
# route to the internet), through the image's own entrypoint and command, as
# a product would: on first start upstream's docker-entrypoint.sh
# initialises the data directory from MARIADB_ROOT_PASSWORD, loads the time
# zone tables and creates the healthcheck user. Writable: the data directory,
# the socket's directory and /tmp, each an emptyDir. The pod restarts its
# container when the server exits (restartPolicy Always): the emptyDir
# outlives that, so a restart reads the data the first start wrote. Ready
# once upstream's healthcheck.sh says InnoDB is up. Waits until Ready; on
# failure prints the pod's logs and returns 1. Uses TEST_RUN_AS_USER,
# TEST_NO_INTERNET_INIT and TEST_TIMEOUT as deploy.sh does.
# With a TLS secret (mariadb_tls), the server is started with its
# certificate, key and CA: 10.11 turns TLS on only when it is given a
# certificate (sql/mysqld.cc, init_ssl), unlike 11.4 and later, which make
# their own. The options are the container's args, after the entrypoint, as
# a chart would pass them.
mariadb_pod() {
  local ns=$1 pod=$2 label=$3 image=$4 password=$5 tls=${6:-} init_list
  init_list=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)
  jq -n --arg pod "$pod" --arg label "$label" --arg image "$image" --arg password "$password" \
    --arg uid "${TEST_RUN_AS_USER:-}" --argjson init "$init_list" --arg tls "$tls" '
    {
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $pod, labels: { "stakater.com/functional": $label, "stakater.com/no-internet": "true",
      "stakater.com/mariadb-server": $pod } },
    spec: {
      restartPolicy: "Always", automountServiceAccountToken: false, terminationGracePeriodSeconds: 30,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)),
      volumes: ([ { name: "data", emptyDir: {} }, { name: "run", emptyDir: {} }, { name: "tmp", emptyDir: {} } ]
        + (if $tls == "" then [] else [ { name: "tls", secret: { secretName: $tls, defaultMode: 292 } } ] end)),
      initContainers: $init,
      containers: [ ({
        name: "mariadb", image: $image, imagePullPolicy: "IfNotPresent",
        env: [ { name: "MARIADB_ROOT_PASSWORD", value: $password } ],
        ports: [ { name: "mysql", containerPort: 3306 } ],
        volumeMounts: ([ { name: "data", mountPath: "/var/lib/mysql" }, { name: "run", mountPath: "/run/mariadb" },
          { name: "tmp", mountPath: "/tmp" } ]
          + (if $tls == "" then [] else [ { name: "tls", mountPath: "/etc/mysql/tls", readOnly: true } ] end)),
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
        readinessProbe: { exec: { command: [ "healthcheck.sh", "--connect", "--innodb_initialized" ] },
          periodSeconds: 2, failureThreshold: 150 }
      } + (if $tls == "" then {} else { args: [ "mariadbd", "--ssl-ca=/etc/mysql/tls/ca.crt",
        "--ssl-cert=/etc/mysql/tls/tls.crt", "--ssl-key=/etc/mysql/tls/tls.key" ] } end)) ]
    } }' | kubectl -n "$ns" apply -f - >/dev/null || return 1
  if ! kubectl -n "$ns" wait --for=condition=Ready "pod/$pod" --timeout="$((${TEST_TIMEOUT:-90} * 3))s" >/dev/null 2>&1; then
    echo "mariadb_pod: $pod did not become Ready: MariaDB did not start" >&2
    kubectl -n "$ns" logs "$pod" --all-containers --tail=30 >&2 || true
    return 1
  fi
}

# mariadb_in <namespace> <pod> <password> <sql> [database]: statements as root
# over the server pod's own socket; batch output, no column names.
mariadb_in() {
  kubectl -n "$1" exec "$2" -c mariadb -- env MYSQL_PWD="$3" mariadb -uroot -N -B -e "$4" ${5:+"$5"}
}

# mariadb_tls <namespace> <secret> <label> <DNS name>: a throwaway test CA
# and a server certificate it signs for <DNS name>, made with openssl on the
# host (as images/traefik/smoke/deploy.sh does), as one Secret: ca.crt,
# tls.crt and tls.key. Valid for two days; nothing outside the test trusts
# the CA.
mariadb_tls() {
  local ns=$1 secret=$2 label=$3 name=$4 work rc=0
  command -v openssl >/dev/null || {
    echo "mariadb_tls: openssl is required" >&2
    return 1
  }
  work=$(mktemp -d)
  {
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=mariadb functional test CA" \
      -keyout "$work/ca.key" -out "$work/ca.crt" 2>/dev/null &&
      printf 'subjectAltName=DNS:%s\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' "$name" >"$work/ext" &&
      openssl req -newkey rsa:2048 -nodes -subj "/CN=$name" -keyout "$work/tls.key" -out "$work/tls.csr" 2>/dev/null &&
      openssl x509 -req -in "$work/tls.csr" -CA "$work/ca.crt" -CAkey "$work/ca.key" -CAcreateserial -days 2 \
        -extfile "$work/ext" -out "$work/tls.crt" 2>/dev/null &&
      kubectl -n "$ns" create secret generic "$secret" --from-file=ca.crt="$work/ca.crt" \
        --from-file=tls.crt="$work/tls.crt" --from-file=tls.key="$work/tls.key" \
        --dry-run=client -o yaml | kubectl -n "$ns" apply -f - >/dev/null &&
      kubectl -n "$ns" label secret "$secret" "stakater.com/functional=$label" --overwrite >/dev/null
  } || rc=1
  rm -rf "$work"
  return "$rc"
}

# mariadb_service <namespace> <pod> <label>: a Service named as the server
# pod, so a client in the namespace reaches it by the name its certificate
# carries.
mariadb_service() {
  jq -n --arg pod "$2" --arg label "$3" '{
    apiVersion: "v1", kind: "Service",
    metadata: { name: $pod, labels: { "stakater.com/functional": $label } },
    spec: { selector: { "stakater.com/mariadb-server": $pod }, ports: [ { name: "mysql", port: 3306, targetPort: 3306 } ] }
  }' | kubectl -n "$1" apply -f - >/dev/null
}

# mariadb_client_pod <namespace> <pod> <label> <image> <TLS secret>: a
# client pod from the image under test, started with sleep instead of the
# entrypoint, under restricted pod security with no route to the internet,
# with the test CA (only ca.crt of the secret) at /etc/mysql/ca/ca.crt.
mariadb_client_pod() {
  local ns=$1 pod=$2 label=$3 image=$4 tls=$5 init_list
  init_list=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)
  jq -n --arg pod "$pod" --arg label "$label" --arg image "$image" --arg tls "$tls" \
    --arg uid "${TEST_RUN_AS_USER:-}" --argjson init "$init_list" '{
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $pod, labels: { "stakater.com/functional": $label, "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
      volumes: [ { name: "ca", secret: { secretName: $tls, items: [ { key: "ca.crt", path: "ca.crt" } ] } } ],
      initContainers: $init,
      containers: [ {
        name: "client", image: $image, imagePullPolicy: "IfNotPresent", command: [ "sleep", "3600" ],
        volumeMounts: [ { name: "ca", mountPath: "/etc/mysql/ca", readOnly: true } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
      } ]
    } }' | kubectl -n "$ns" apply -f - >/dev/null || return 1
  kubectl -n "$ns" wait --for=condition=Ready "pod/$pod" --timeout="$((${TEST_TIMEOUT:-90} * 2))s" >/dev/null 2>&1
}
