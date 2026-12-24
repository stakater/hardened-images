#!/usr/bin/env bats
# Functional test for the NATS server (ADR-010, Jira SA-10603). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, in
# the test namespace: after the smoke pod (TEST_POD, the image's default
# command), and after the chart test's install of nats-io/k8s (TEST_POD is
# the chart's pod).
#
# The client is the image itself: the NATS protocol is plain text, and UBI
# minimal's bash speaks it over /dev/tcp, from inside the server's own pod.
# No client image is pinned for it. Every exec has a deadline (bounded).
#
# Proves the image does its job:
#   - publish and subscribe: a message published on a subject reaches its
#     subscriber, through the running server (TEST_POD);
#   - JetStream: a server of this run's own, started from TEST_IMAGE with
#     JetStream and its store on a persistent volume, creates a file stream,
#     stores a message in it, and still has that message after the pod is
#     removed and made again;
# and two controls:
#   - a subscriber on another subject receives nothing of that message;
#   - with a password set, a client with the wrong one is refused, and is
#     told so ("Authorization Violation"), where the right one is served.
# Every subject, stream and object carries a suffix unique to this run, so the
# test can run again in the same namespace (scripts/smoke-test.sh does, T.2).
# With the image replaced by one that does nothing, nothing listens on 4222
# and the server of this run's own never becomes Ready: every case fails.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
  export SERVER=${TEST_POD:?TEST_POD must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN="$(date +%s)$RANDOM"
  export RUN JS="nats-js-$RUN" USER_NAME=functional PASSWORD="pw-$RUN"
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  local uid=${TEST_RUN_AS_USER:-} init=${TEST_NO_INTERNET_INIT:-}
  # The server of this run's own: JetStream with its store on a persistent
  # volume, and a user and password. Restricted pod security, no route to the
  # internet, as the smoke test runs its own pod.
  jq -n --arg name "$JS" --arg image "$IMAGE" --arg uid "$uid" --arg user "$USER_NAME" --arg pass "$PASSWORD" \
    --argjson init "$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)" '{
    apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "ConfigMap", metadata: { name: $name },
      data: { "nats.conf": ([
        "port: 4222",
        "monitor_port: 8222",
        "jetstream {",
        "  store_dir: /data",
        "  max_memory_store: 64MB",
        "  max_file_store: 256MB",
        "}",
        "authorization {",
        ("  user: " + $user),
        ("  password: \"" + $pass + "\""),
        "}" ] | join("\n")) } },
    { apiVersion: "v1", kind: "PersistentVolumeClaim", metadata: { name: $name },
      spec: { accessModes: [ "ReadWriteOnce" ], resources: { requests: { storage: "1Gi" } } } },
    { apiVersion: "v1", kind: "Pod",
      metadata: { name: $name, labels: { "stakater.com/functional": $name, "stakater.com/no-internet": "true" } },
      spec: {
        automountServiceAccountToken: false,
        securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
        initContainers: $init,
        containers: [ {
          name: "nats", image: $image,
          args: [ "--config", "/etc/nats-config/nats.conf" ],
          ports: [ { containerPort: 4222 }, { containerPort: 8222 } ],
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ "ALL" ] } },
          readinessProbe: { httpGet: { path: "/healthz", port: 8222 }, periodSeconds: 2 },
          volumeMounts: [ { name: "config", mountPath: "/etc/nats-config", readOnly: true },
                          { name: "data", mountPath: "/data" } ]
        } ],
        volumes: [ { name: "config", configMap: { name: $name } },
                   { name: "data", persistentVolumeClaim: { claimName: $name } } ]
      } } ] }' | kubectl -n "$NS" apply -f - >/dev/null || {
    echo "could not start this run's JetStream server" >&2
    return 1
  }
  if ! kubectl -n "$NS" wait --for=condition=Ready "pod/$JS" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
    kubectl -n "$NS" logs "$JS" --tail=20 >&2 2>&1 || true
    echo "this run's JetStream server did not become Ready" >&2
    return 1
  fi
}

teardown_file() {
  # Wait for the pod: the smoke test's mutation step replaces the image in
  # every pod still in the namespace. The volume goes with its claim.
  kubectl -n "$NS" delete pod "$JS" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pvc,configmap "$JS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# Runs in the server's pod: two connections, a subscriber on $1 (sid 1) and on
# $2 (sid 2), and a publisher of $3 on $1. Each waits for the server's PONG,
# so the subscriptions are in place before the message is sent. Prints, with
# the carriage returns removed, what the subscriber receives in 3 seconds.
# shellcheck disable=SC2016 # the script runs in the pod's bash
PUBSUB='
pong() {
  local l
  while IFS= read -r -t 5 l <&"$1"; do
    l=${l%$'"'"'\r'"'"'}
    case $l in PONG) return 0 ;; -ERR*) echo "$l"; return 1 ;; esac
  done
  echo "no PONG from the server on connection $1"; return 1
}
exec 3<>/dev/tcp/127.0.0.1/4222 || exit 1
exec 4<>/dev/tcp/127.0.0.1/4222 || exit 1
printf "CONNECT {\"verbose\":false,\"pedantic\":false}\r\nSUB %s 1\r\nSUB %s 2\r\nPING\r\n" "$1" "$2" >&3
pong 3 || exit 1
printf "CONNECT {\"verbose\":false,\"pedantic\":false}\r\nPUB %s %d\r\n%s\r\nPING\r\n" "$1" "${#3}" "$3" >&4
pong 4 || exit 1
while IFS= read -r -t 3 l <&3; do printf "%s\n" "${l%$'"'"'\r'"'"'}"; done
exit 0'

# Runs in the server's pod: one connection with the CONNECT options $1. On the
# server's PONG it sends $2 (printf %b: \r\n are line ends) and prints what
# comes back in $3 seconds. A refused CONNECT prints the server's -ERR line
# and exits 3.
# shellcheck disable=SC2016 # the script runs in the pod's bash
SESSION='
exec 3<>/dev/tcp/127.0.0.1/4222 || exit 1
printf "CONNECT %s\r\nPING\r\n" "$1" >&3
ok=
while IFS= read -r -t 5 l <&3; do
  l=${l%$'"'"'\r'"'"'}
  case $l in PONG) ok=1; break ;; -ERR*) echo "$l"; exit 3 ;; esac
done
[ -n "$ok" ] || { echo "no PONG from the server"; exit 1; }
printf "%b" "$2" >&3
while IFS= read -r -t "$3" l <&3; do printf "%s\n" "${l%$'"'"'\r'"'"'}"; done
exit 0'

pubsub() { bounded 60 kubectl -n "$NS" exec "$SERVER" -- bash -c "$PUBSUB" _ "$@"; }
# session <pod> <CONNECT options> <protocol> <seconds>
session() { bounded 60 kubectl -n "$NS" exec "$1" -- bash -c "$SESSION" _ "$2" "$3" "$4"; }
auth() { printf '{"verbose":false,"pedantic":false,"user":"%s","pass":"%s"}' "$USER_NAME" "$1"; }
# request <subject> <body>: a request with this run's inbox as the reply
# subject, as protocol text for session: line ends written as \r\n, which
# session's printf %b turns into CR LF in the pod (so $(...) strips none). The
# body must hold no backslash.
request() { printf 'SUB _INBOX.%s.* 1\\r\\nPUB %s _INBOX.%s.1 %d\\r\\n%s\\r\\nPING\\r\\n' "$RUN" "$1" "$RUN" "${#2}" "$2"; }

@test "a message published on a subject reaches its subscriber" {
  run pubsub "orders.$RUN" "other.$RUN" "hello-$RUN"
  assert_success
  # "MSG <subject> <sid> <bytes>", then the payload.
  assert_line "MSG orders.$RUN 1 $((6 + ${#RUN}))"
  assert_line "hello-$RUN"
}

@test "control: a subscriber on another subject receives nothing of it" {
  run pubsub "orders.$RUN" "other.$RUN" "hello-$RUN"
  assert_success
  # The message did arrive, on its own subject: the control is not a dead
  # server.
  assert_line "hello-$RUN"
  refute_line --regexp "^MSG other\\.$RUN "
  refute_line --regexp "^MSG [^ ]+ 2 "
}

@test "JetStream: a file stream stores a message, and still has it after the pod is made again" {
  local stream="S$RUN" msg="kept-$RUN" login create proto data
  # Bodies are built first: a JSON body quoted inside $(...) inside quotes is
  # split by bash 3.2.
  login=$(auth "$PASSWORD")
  create=$(printf '{"name":"%s","subjects":["events.%s"],"storage":"file","num_replicas":1}' "$stream" "$RUN")
  proto=$(request "\$JS.API.STREAM.CREATE.$stream" "$create")
  run session "$JS" "$login" "$proto" 3
  assert_success
  assert_output --partial '"type":"io.nats.jetstream.api.v1.stream_create_response"'
  assert_output --partial "\"name\":\"$stream\""
  refute_output --partial '"error"'
  # Published with a reply subject, the message is acknowledged by the stream.
  proto=$(request "events.$RUN" "$msg")
  run session "$JS" "$login" "$proto" 3
  assert_success
  assert_output --partial "\"stream\":\"$stream\""
  assert_output --partial '"seq":1}'

  restart_pod "$NS" "$JS" "$((TIMEOUT * 2))" || fail "the JetStream server did not come back after its pod was made again"

  proto=$(request "\$JS.API.STREAM.MSG.GET.$stream" '{"seq":1}')
  run session "$JS" "$login" "$proto" 3
  assert_success
  refute_output --partial '"error"'
  data=$(printf '%s' "$msg" | base64)
  assert_output --partial "\"subject\":\"events.$RUN\""
  assert_output --partial "\"data\":\"$data\""
}

@test "control: with a password set, a client with the wrong one is refused" {
  run session "$JS" "$(auth "wrong-$RUN")" "" 1
  assert_failure 3
  assert_output --partial "Authorization Violation"
  # The right one is served by the same server.
  run session "$JS" "$(auth "$PASSWORD")" 'PING\r\n' 1
  assert_success
  assert_line PONG
}
