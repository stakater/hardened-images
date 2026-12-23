#!/usr/bin/env bash
# Helpers shared by functional tests (images/<name>/functional/test.sh).
# Source it:  . "$(dirname "$0")/../../../scripts/functional-lib.sh"
# Uses only kubectl and jq, like the tests themselves.

# restart_pod <namespace> <pod> <timeout seconds> [extra arguments for kubectl delete]
# Remove a pod and make it again from its own definition, then wait until it
# is Ready. With "--grace-period=0 --force" the process is killed with no
# chance to write anything out. For a test of what survives a restart; the
# pod's data must be on a volume that outlives it.
restart_pod() {
  local ns=$1 pod=$2 timeout=$3 extra=${4:-} spec
  spec=$(kubectl -n "$ns" get pod "$pod" -o json | jq '{
    apiVersion, kind,
    metadata: { name: .metadata.name, labels: .metadata.labels },
    spec: (.spec | del(.nodeName, .serviceAccount, .serviceAccountName, .tolerations, .priority, .preemptionPolicy,
      .schedulerName, .dnsPolicy, .enableServiceLinks, .terminationGracePeriodSeconds)) }') || return 1
  # shellcheck disable=SC2086 # the extra arguments are several words on purpose
  kubectl -n "$ns" delete pod "$pod" --wait=true --timeout=90s $extra >/dev/null 2>&1 || return 1
  # A forced delete returns before the old process is gone; give it a moment
  # to let go of its data.
  sleep 5
  printf '%s' "$spec" | kubectl -n "$ns" apply -f - >/dev/null || return 1
  kubectl -n "$ns" wait --for=condition=Ready "pod/$pod" --timeout="${timeout}s" >/dev/null 2>&1
}

# client_pod <namespace> <name> <UID or empty> [image]
# Start a small pod (UBI minimal, which has curl) to make requests from inside
# the cluster that kubectl's own proxy cannot make: a form post, a header.
# Runs under restricted pod security. Needs UBI_MINIMAL_IMAGE (tools.env).
# Another client image (pinned in tools.env) may be given; it needs sleep.
client_pod() {
  local ns=$1 name=$2 uid=${3:-} image=${4:-${UBI_MINIMAL_IMAGE:-}}
  # A client of the same name left by an earlier run may still be terminating
  # (a test deletes it without waiting): applying over it changes nothing, it
  # still looks Ready, and exec into it then fails. Seen on OpenShift,
  # 2026-12-04 (pushgateway's second run). Wait until it is gone.
  kubectl -n "$ns" delete pod "$name" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || return 1
  jq -n --arg name "$name" --arg image "${image:?UBI_MINIMAL_IMAGE must be set (tools.env)}" --arg uid "$uid" '{
    apiVersion: "v1", kind: "Pod", metadata: { name: $name },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false,
      securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
      containers: [ {
        name: "client", image: $image, command: [ "sleep", "3600" ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
      } ]
    } }' | kubectl -n "$ns" apply -f - >/dev/null || return 1
  kubectl -n "$ns" wait --for=condition=Ready "pod/$name" --timeout=120s >/dev/null 2>&1
}

# unserved <group/version> <resource...>
# Print, one per line, the resources of the list the API server does not serve
# at that group/version (all of them where it serves no such group/version).
# Fails if discovery cannot be read. For a smoke deploy that installs a CRD
# only where nothing serves it yet and never changes one that is served: on
# OpenShift the Ingress Operator owns the Gateway API CRDs and refuses any
# change to them (run 47387933236, 2026-12-04).
unserved() {
  local gv=$1 out have r
  shift
  if out=$(kubectl get --raw "/apis/$gv" 2>&1); then
    have=$(jq -r '.resources[].name' <<<"$out") || return 1
  else
    grep -q NotFound <<<"$out" || return 1
    have=
  fi
  for r in "$@"; do grep -qx "$r" <<<"$have" || echo "$r"; done
}

# eventually <seconds> <command...>: run the command until it succeeds, every
# two seconds, for at most <seconds>. Exits with the command's last status.
eventually() {
  local deadline=$(($(date +%s) + $1)) rc=0
  shift
  while :; do
    if "$@"; then return 0; else rc=$?; fi
    [ "$(date +%s)" -lt "$deadline" ] || return "$rc"
    sleep 2
  done
}

# bounded <seconds> <command...>: run an external command (not a shell
# function: its children would outlive the kill), and stop it with SIGTERM if
# it is still running after <seconds>. Exits with the command's status, 143
# when it was stopped, and says so on stderr. kubectl exec has no deadline of
# its own: on OpenShift one exec into a freshly restored PostgreSQL pod sat
# silent for ten minutes and then returned nothing (plugin-barman-cloud,
# run 50587894848, issue #546), longer than the wait it was part of.
bounded() {
  local secs=$1 pid watcher rc=0
  shift
  "$@" &
  pid=$!
  # The watcher writes nowhere: a sleep left holding the caller's stdout
  # would keep $(...) waiting for the full <seconds>.
  (sleep "$secs" && kill "$pid") >/dev/null 2>&1 &
  watcher=$!
  wait "$pid" || rc=$?
  kill "$watcher" >/dev/null 2>&1 || true
  wait "$watcher" 2>/dev/null || true
  [ "$rc" -ne 143 ] || echo "bounded: stopped after ${secs}s: $*" >&2
  return "$rc"
}

# turn_relay <namespace> <name> <TURN server host:port> <username> <password> <peer ip:port> <UID or empty>
# Send UDP packets for a few seconds to a peer through a TURN server, from a
# pod in the namespace, with mediactl (MEDIACTL_IMAGE, tools.env), and succeed
# only if they come back: the peer is an echo server. mediactl exits non-zero
# when nothing came back. Prints what mediactl said. For the STUNner images.
turn_relay() {
  local ns=$1 name=$2 server=$3 user=$4 pass=$5 peer=$6 uid=${7:-} phase deadline
  jq -n --arg name "$name" --arg image "${MEDIACTL_IMAGE:?MEDIACTL_IMAGE must be set (tools.env)}" --arg uid "$uid" \
    --arg server "turn:$server?transport=udp" --arg user "$user" --arg pass "$pass" --arg peer "$peer" '{
    apiVersion: "v1", kind: "Pod", metadata: { name: $name },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false,
      securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
      containers: [ {
        name: "client", image: $image, imagePullPolicy: "IfNotPresent",
        command: [ "mediactl", "turn", "send", "-t", "3s", "--username", $user, "--password", $pass, $server, $peer ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
      } ]
    } }' | kubectl -n "$ns" apply -f - >/dev/null || return 1
  deadline=$(($(date +%s) + 90))
  while :; do
    phase=$(kubectl -n "$ns" get pod "$name" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    case "$phase" in Succeeded | Failed) break ;; esac
    [ "$(date +%s)" -lt "$deadline" ] || break
    sleep 2
  done
  kubectl -n "$ns" logs "$name" 2>&1 | tail -n 5
  kubectl -n "$ns" delete pod "$name" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  [ "$phase" = Succeeded ]
}

# valkey_pod <namespace> <pod> <label> <image> [arguments...]
# Start a Valkey image as a pod under restricted pod security (an arbitrary
# UID in group 0 when TEST_RUN_AS_USER is set, read-only root filesystem, no
# capabilities), with no route to the internet and an emptyDir at /data, the
# image's working directory (story L.2a). With no arguments the image runs
# its own default command; arguments replace that command, as they would in
# a product's pod spec. Ready when valkey-cli PING answers: a server that
# exits (a module that does not load) never is. Waits until Ready; on failure
# prints the pod's logs and returns 1. Uses TEST_RUN_AS_USER,
# TEST_NO_INTERNET_INIT and TEST_TIMEOUT as deploy.sh does.
valkey_pod() {
  local ns=$1 pod=$2 label=$3 image=$4 init_list args='[]'
  shift 4
  init_list=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)
  # The arguments as a JSON list, one per line: jq's own --args would read an
  # argument such as --save as one of its options (seen in CI, 2026-12-09).
  [ "$#" -eq 0 ] || args=$(printf '%s\n' "$@" | jq -R . | jq -cs .)
  jq -n --arg pod "$pod" --arg label "$label" --arg image "$image" \
    --arg uid "${TEST_RUN_AS_USER:-}" --argjson init "$init_list" --argjson args "$args" '
    {
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $pod, labels: { "stakater.com/functional": $label, "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 2,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
      volumes: [ { name: "data", emptyDir: {} } ],
      initContainers: $init,
      containers: [ ({
        name: "valkey", image: $image, imagePullPolicy: "IfNotPresent",
        volumeMounts: [ { name: "data", mountPath: "/data" } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
        readinessProbe: { exec: { command: [ "valkey-cli", "PING" ] }, periodSeconds: 2, failureThreshold: 60 }
      } + (if ($args | length) > 0 then { args: $args } else {} end)) ]
    } }' | kubectl -n "$ns" apply -f - >/dev/null || return 1
  if ! kubectl -n "$ns" wait --for=condition=Ready "pod/$pod" --timeout="$((${TEST_TIMEOUT:-90} * 2))s" >/dev/null 2>&1; then
    echo "valkey_pod: $pod did not become Ready: Valkey did not start" >&2
    kubectl -n "$ns" logs "$pod" --all-containers --tail=20 >&2 || true
    return 1
  fi
}

# valkey_cli <namespace> <pod> <arguments...>: one command, as a client would
# send it, inside the pod. valkey-cli exits 0 on an error reply; the reply is
# printed, so a test checks it.
valkey_cli() {
  local ns=$1 pod=$2
  shift 2
  kubectl -n "$ns" exec "$pod" -c valkey -- valkey-cli "$@"
}

# valkey_cli_auth <namespace> <pod> <args...>
# As valkey_cli, for a Valkey whose ACL authentication is on: the hardened
# chart's defaults (charts/valkey, story C.2). The password is taken from the
# environment the chart already gives the container (VALKEY_PROBE_PASSWORD, from
# the users secret by secretKeyRef) and exported inside the pod as VALKEYCLI_AUTH,
# which is what valkey-cli reads. It is therefore never an argument, never in
# this process, and never in a log - the same reason the chart's own probes do it
# this way (CLAUDE.md: never read, echo or inline a secret's value).
valkey_cli_auth() {
  local ns=$1 pod=$2
  shift 2
  # shellcheck disable=SC2016 # expanded by the pod's shell, not this one: the
  # password must never become an argument here
  kubectl -n "$ns" exec "$pod" -c valkey -- sh -c \
    'VALKEYCLI_AUTH="${VALKEY_PROBE_PASSWORD:-}"; export VALKEYCLI_AUTH; exec valkey-cli "$@"' valkey-cli "$@"
}

# postgres_pod <namespace> <pod> <label> <image>
# Start PostgreSQL (images/postgresql-<major>) as one pod under restricted pod
# security, no route to the internet, read-only root filesystem: initdb into
# an emptyDir, then the server with pgaudit (pgaudit.log = ddl) and
# pg_stat_statements preloaded, listening on its socket in /tmp only. The UID
# is TEST_RUN_AS_USER, or the cluster's: PostgreSQL needs a passwd entry for
# it, which the pod gives through nss_wrapper, installed in the image for
# this. Ready once pg_isready answers.
postgres_pod() {
  local ns=$1 pod=$2 label=$3 image=$4 init_list
  init_list=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)
  # shellcheck disable=SC2016 # expanded by the pod's shell, not this one
  local script='set -e
echo "postgres:x:$(id -u):0:PostgreSQL:/var/lib/postgresql/data:/bin/bash" >/tmp/passwd
export NSS_WRAPPER_PASSWD=/tmp/passwd NSS_WRAPPER_GROUP=/etc/group LD_PRELOAD=libnss_wrapper.so
initdb -D /var/lib/postgresql/data/pgdata -U postgres --auth=trust >/dev/null
exec postgres -D /var/lib/postgresql/data/pgdata -c listen_addresses= -c unix_socket_directories=/tmp \
  -c shared_preload_libraries=pgaudit,pg_stat_statements -c pgaudit.log=ddl'
  jq -n --arg pod "$pod" --arg label "$label" --arg image "$image" --arg script "$script" \
    --arg uid "${TEST_RUN_AS_USER:-}" --argjson init "$init_list" '
    {
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $pod, labels: { "stakater.com/functional": $label, "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 2,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)),
      volumes: [ { name: "data", emptyDir: {} }, { name: "tmp", emptyDir: {} } ],
      initContainers: $init,
      containers: [ {
        name: "postgres", image: $image, imagePullPolicy: "IfNotPresent",
        command: [ "/bin/bash", "-c", $script ],
        volumeMounts: [ { name: "data", mountPath: "/var/lib/postgresql/data" }, { name: "tmp", mountPath: "/tmp" } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
        readinessProbe: { exec: { command: [ "pg_isready", "-h", "/tmp", "-U", "postgres" ] }, periodSeconds: 2, failureThreshold: 90 }
      } ]
    } }' | kubectl -n "$ns" apply -f - >/dev/null || return 1
  if ! kubectl -n "$ns" wait --for=condition=Ready "pod/$pod" --timeout="$((${TEST_TIMEOUT:-90} * 2))s" >/dev/null 2>&1; then
    echo "postgres_pod: $pod did not become Ready: PostgreSQL did not start" >&2
    kubectl -n "$ns" logs "$pod" --all-containers --tail=20 >&2 || true
    return 1
  fi
}

# psql_in <namespace> <pod> <sql> [database]: one statement as the superuser,
# over the pod's socket; unaligned, tuples only.
psql_in() {
  kubectl -n "$1" exec "$2" -c postgres -- psql -X -v ON_ERROR_STOP=1 -h /tmp -U postgres -d "${4:-postgres}" -tAc "$3"
}
