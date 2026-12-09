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

# client_pod <namespace> <name> <UID or empty>
# Start a small pod (UBI minimal, which has curl) to make requests from inside
# the cluster that kubectl's own proxy cannot make: a form post, a header.
# Runs under restricted pod security. Needs UBI_MINIMAL_IMAGE (tools.env).
client_pod() {
  local ns=$1 name=$2 uid=${3:-}
  # A client of the same name left by an earlier run may still be terminating
  # (a test deletes it without waiting): applying over it changes nothing, it
  # still looks Ready, and exec into it then fails. Seen on OpenShift,
  # 2026-12-04 (pushgateway's second run). Wait until it is gone.
  kubectl -n "$ns" delete pod "$name" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || return 1
  jq -n --arg name "$name" --arg image "${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}" --arg uid "$uid" '{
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

# valkey_pod <namespace> <pod> <label> <module.so,...|""> [init image...]
# Start Red Hat's Valkey (VALKEY_IMAGE, tools.env) as a pod under restricted
# pod security, with no route to the internet, each init image (with its own
# entrypoint and arguments) copying its module into /usr/lib64/valkey/modules,
# an emptyDir, and --loadmodule for each named .so (story L.2). Valkey exits if
# a module does not load, so the pod is Ready only when every one loaded. With
# no module and no init image it is the control: a plain Valkey. Waits until
# Ready; on failure prints the pod's state and returns 1. Uses
# TEST_RUN_AS_USER, TEST_NO_INTERNET_INIT and TEST_TIMEOUT as deploy.sh does.
valkey_pod() {
  local ns=$1 pod=$2 label=$3 modules=$4 init_list
  shift 4
  init_list=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)
  jq -n --arg pod "$pod" --arg label "$label" --arg valkey "${VALKEY_IMAGE:?VALKEY_IMAGE must be set (tools.env)}" \
    --arg uid "${TEST_RUN_AS_USER:-}" --arg modules "$modules" --argjson init "$init_list" \
    --args '$ARGS.positional as $images
    | { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } as $restricted
    | {
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $pod, labels: { "stakater.com/functional": $label, "stakater.com/no-internet": "true" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 2,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
      volumes: [ { name: "modules", emptyDir: {} }, { name: "data", emptyDir: {} } ],
      initContainers: ($init + [ $images | to_entries[] | {
        name: ("module-" + (.key | tostring)), image: .value, imagePullPolicy: "IfNotPresent",
        volumeMounts: [ { name: "modules", mountPath: "/modules" } ], securityContext: $restricted } ]),
      containers: [ {
        name: "valkey", image: $valkey, imagePullPolicy: "IfNotPresent",
        args: ([ "--bind", "127.0.0.1", "--dir", "/data", "--save", "", "--appendonly", "no" ]
          + [ $modules | split(",")[] | select(. != "") | "--loadmodule", ("/usr/lib64/valkey/modules/" + .) ]),
        volumeMounts: [ { name: "modules", mountPath: "/usr/lib64/valkey/modules", readOnly: true },
                        { name: "data", mountPath: "/data" } ],
        securityContext: $restricted,
        readinessProbe: { exec: { command: [ "valkey-cli", "PING" ] }, periodSeconds: 2, failureThreshold: 60 }
      } ]
    } }' "$@" | kubectl -n "$ns" apply -f - >/dev/null || return 1
  if ! kubectl -n "$ns" wait --for=condition=Ready "pod/$pod" --timeout="$((${TEST_TIMEOUT:-90} * 2))s" >/dev/null 2>&1; then
    echo "valkey_pod: $pod did not become Ready: Valkey did not start with its modules" >&2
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
