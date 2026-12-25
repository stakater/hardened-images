#!/usr/bin/env bash
# Helpers for this image's smoke deploy and functional test (sourced by
# smoke/deploy.sh and functional/test.bats). Kept in the image's own
# directory so a change here tests this image only; the other MariaDB lines
# (SA-10534, SA-10536 to SA-10539) copy it with the rest of the directory.

# mariadb_line: the line this directory builds, from its name
# (images/mariadb-12-3 -> 12.3).
mariadb_line() {
  local dir
  dir=$(basename "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)")
  dir=${dir#mariadb-}
  echo "${dir//-/.}"
}

# mariadb_pod <namespace> <pod> <label> <image> <root password>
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
mariadb_pod() {
  local ns=$1 pod=$2 label=$3 image=$4 password=$5 init_list
  init_list=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)
  jq -n --arg pod "$pod" --arg label "$label" --arg image "$image" --arg password "$password" \
    --arg uid "${TEST_RUN_AS_USER:-}" --argjson init "$init_list" '
    {
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $pod, labels: { "stakater.com/functional": $label, "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Always", automountServiceAccountToken: false, terminationGracePeriodSeconds: 30,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)),
      volumes: [ { name: "data", emptyDir: {} }, { name: "run", emptyDir: {} }, { name: "tmp", emptyDir: {} } ],
      initContainers: $init,
      containers: [ {
        name: "mariadb", image: $image, imagePullPolicy: "IfNotPresent",
        env: [ { name: "MARIADB_ROOT_PASSWORD", value: $password } ],
        ports: [ { name: "mysql", containerPort: 3306 } ],
        volumeMounts: [ { name: "data", mountPath: "/var/lib/mysql" }, { name: "run", mountPath: "/run/mariadb" },
          { name: "tmp", mountPath: "/tmp" } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
        readinessProbe: { exec: { command: [ "healthcheck.sh", "--connect", "--innodb_initialized" ] },
          periodSeconds: 2, failureThreshold: 150 }
      } ]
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
