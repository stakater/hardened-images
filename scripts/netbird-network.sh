#!/usr/bin/env bash
# A small NetBird network in a test namespace, for the functional tests of the
# NetBird signal and relay servers (images/netbird-signal, images/netbird-relay,
# SA-11079). Uses only kubectl and jq, like the tests themselves.
#
#   scripts/netbird-network.sh up
#     Our published management server (NETBIRD_MANAGEMENT_IMAGE, tools.env) as
#     the pod netbird-management, the signal server NETBIRD_TEST_SIGNAL_IMAGE as
#     the Deployment netbird-signal, and, when NETBIRD_TEST_RELAY_IMAGE is set,
#     that relay server as the Deployment netbird-relay, each with a Service
#     (management, signal, relay). The servers are Deployments with Recreate, so
#     the smoke test's mutation check replaces the one under test in place. The
#     first user and a reusable setup key are made once per namespace, through
#     the management API, and kept in the Secret netbird-network; the relay's
#     secret in netbird-relay-auth. A second 'up' in the same namespace finds the
#     same network.
#
#   scripts/netbird-network.sh peer <name> [relay] [cut-off-from <server>]
#     A NetBird client (NETBIRD_IMAGE, tools.env: our published client) as the
#     pod <name>, registered with the setup key. 'relay' forces every connection
#     of the peer through the relay (NB_FORCE_RELAY). 'cut-off-from signal' or
#     'cut-off-from relay' adds a NetworkPolicy that lets the peer reach only the
#     management server (and the signal server, when cut off from the relay),
#     and DNS: a control. A cut-off peer does not carry the
#     stakater.com/no-internet label: that policy allows every namespace, and
#     policies add up, so it would let the peer reach the server it is cut off
#     from. Its own policy is stricter (no internet either), and the
#     no-internet init container still holds it back until egress is blocked,
#     so the cut-off is in force before the client starts.
#
# Everything runs under restricted pod security: non-root, a read-only root
# filesystem, no capabilities. The client runs in userspace mode (upstream's
# rootless settings, kept in our image), so it needs no TUN device and no
# NET_ADMIN: no security profile is needed (owner's question of 2026-12-30).
#
# Environment: TEST_NAMESPACE, TEST_TIMEOUT, TEST_RUN_AS_USER and
# TEST_NO_INTERNET_INIT, as the smoke test gives them.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)
# shellcheck source=scripts/functional-lib.sh
. "$(dirname "$0")/functional-lib.sh"

psc() { # the pod security context
  jq -cn --arg uid "$uid" '{ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
    + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)'
}
SC='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'

up() {
  local mgmt=${NETBIRD_MANAGEMENT_IMAGE:?NETBIRD_MANAGEMENT_IMAGE must be set (tools.env)}
  local signal=${NETBIRD_TEST_SIGNAL_IMAGE:?NETBIRD_TEST_SIGNAL_IMAGE must be set}
  local relay=${NETBIRD_TEST_RELAY_IMAGE:-} key secret relay_cfg servers
  # The relay's secret, which management signs the relay tokens of the peers
  # with, made once per namespace.
  if [ -n "$relay" ] && ! kubectl -n "$NS" get secret netbird-relay-auth >/dev/null 2>&1; then
    kubectl -n "$NS" create secret generic netbird-relay-auth \
      --from-literal=secret="$(head -c 32 /dev/urandom | base64 | tr -d '\n=/+')" >/dev/null
  fi
  secret=''
  [ -z "$relay" ] || secret=$(kubectl -n "$NS" get secret netbird-relay-auth -o jsonpath='{.data.secret}' | base64 -d)
  relay_cfg=$(if [ -n "$relay" ]; then jq -cn --arg s "$secret" '{ Addresses: ["rel://relay:8080"], CredentialsTTL: "24h", Secret: $s }'; else echo null; fi)
  # The management server's configuration: as images/netbird-management's
  # smoke test (SQLite, the embedded identity provider), with the signal
  # server of this namespace, the relay when there is one, and no STUN server.
  if ! kubectl -n "$NS" get secret netbird-management-config >/dev/null 2>&1; then
    key=$(head -c 32 /dev/urandom | base64 | tr -d '\n')
    jq -n --arg key "$key" --argjson relay "$relay_cfg" '{
      Stuns: [],
      Signal: { Proto: "http", URI: "signal:10000" },
      Datadir: "/var/lib/netbird",
      DataStoreEncryptionKey: $key,
      StoreConfig: { Engine: "sqlite" },
      EmbeddedIdP: { Enabled: true, Issuer: "http://management:8080/oauth2", DashboardRedirectURIs: ["http://127.0.0.1/nb-auth"] }
    } + (if $relay == null then {} else { Relay: $relay } end)' |
      kubectl -n "$NS" create secret generic netbird-management-config --from-file=management.json=/dev/stdin >/dev/null
  fi

  jq -n --arg mgmt "$mgmt" --arg signal "$signal" --arg relay "$relay" --arg secret "$secret" \
    --argjson psc "$(psc)" --argjson sc "$SC" --argjson init "$init_list" '
    def labels($n): { "app.kubernetes.io/name": $n, "stakater.com/no-internet": "true" };
    def podspec($name; $image; $args; $env; $ports; $probe; $mounts; $volumes):
      { automountServiceAccountToken: false, terminationGracePeriodSeconds: 5, securityContext: $psc,
        initContainers: $init,
        containers: [ { name: $name, image: $image, imagePullPolicy: "IfNotPresent", args: $args, env: $env,
          ports: $ports, securityContext: $sc, readinessProbe: $probe, volumeMounts: $mounts } ],
        volumes: $volumes };
    def deployment($name; $spec):
      { apiVersion: "apps/v1", kind: "Deployment", metadata: { name: ("netbird-" + $name) },
        spec: { replicas: 1, strategy: { type: "Recreate" },
          selector: { matchLabels: { "app.kubernetes.io/name": ("netbird-" + $name) } },
          template: { metadata: { labels: labels("netbird-" + $name) }, spec: $spec } } };
    def service($name; $ports):
      { apiVersion: "v1", kind: "Service", metadata: { name: $name },
        spec: { selector: { "app.kubernetes.io/name": ("netbird-" + $name) }, ports: $ports } };
    { apiVersion: "v1", kind: "List", items: ([
      { apiVersion: "v1", kind: "Pod", metadata: { name: "netbird-management", labels: labels("netbird-management") },
        spec: (podspec("management"; $mgmt;
          [ "--port", "8080", "--log-file", "console", "--config", "/etc/netbird/management.json",
            "--datadir", "/var/lib/netbird", "--disable-anonymous-metrics" ];
          [ { name: "NB_DISABLE_GEOLOCATION", value: "true" }, { name: "NB_SETUP_PAT_ENABLED", value: "true" } ];
          [ { containerPort: 8080 } ];
          { httpGet: { path: "/api/instance", port: 8080 }, periodSeconds: 3, failureThreshold: 60 };
          [ { name: "config", mountPath: "/etc/netbird", readOnly: true }, { name: "data", mountPath: "/var/lib/netbird" } ];
          [ { name: "config", secret: { secretName: "netbird-management-config" } }, { name: "data", emptyDir: {} } ])
          + { restartPolicy: "Always" }) },
      deployment("signal"; podspec("signal"; $signal; [ "--log-file", "console" ]; [];
        [ { containerPort: 10000 }, { containerPort: 9090 } ];
        { httpGet: { path: "/metrics", port: 9090 }, periodSeconds: 3, failureThreshold: 60 };
        [ { name: "data", mountPath: "/var/lib/netbird" } ]; [ { name: "data", emptyDir: {} } ])),
      service("management"; [ { name: "http", port: 8080, targetPort: 8080 } ]),
      service("signal"; [ { name: "grpc", port: 10000, targetPort: 10000 } ])
    ] + (if $relay == "" then [] else [
      deployment("relay"; podspec("relay"; $relay;
        [ "--listen-address", ":8080", "--exposed-address", "rel://relay:8080", "--log-file", "console" ];
        [ { name: "NB_AUTH_SECRET", value: $secret } ];
        [ { containerPort: 8080, protocol: "TCP" }, { containerPort: 8080, protocol: "UDP" }, { containerPort: 9090 }, { containerPort: 9000 } ];
        { httpGet: { path: "/health", port: 9000 }, periodSeconds: 3, failureThreshold: 60 };
        []; [])),
      # The health check of the relay connects to itself at its exposed
      # address, this Service, before the pod is Ready: so the Service routes
      # to it while it is not Ready yet.
      (service("relay"; [ { name: "ws", port: 8080, targetPort: 8080, protocol: "TCP" }, { name: "quic", port: 8080, targetPort: 8080, protocol: "UDP" } ])
        | .spec.publishNotReadyAddresses = true)
    ] end)) }' | kubectl -n "$NS" apply -f - >/dev/null

  servers="pod/netbird-management deployment/netbird-signal"
  [ -z "$relay" ] || servers="$servers deployment/netbird-relay"
  for s in $servers; do
    case "$s" in
      pod/*) kubectl -n "$NS" wait --for=condition=Ready "$s" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 ;;
      *) kubectl -n "$NS" rollout status "$s" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 ;;
    esac || {
      echo "netbird-network: $s did not become ready within $((TIMEOUT * 2))s" >&2
      kubectl -n "$NS" logs "$s" --tail=20 >&2 || true
      return 1
    }
  done

  # The first user, its personal access token, and a setup key the peers
  # register with. Made once per namespace.
  if ! kubectl -n "$NS" get secret netbird-network >/dev/null 2>&1; then
    local api=http://management:8080/api owner pat setup setup_key
    client_pod "$NS" netbird-api "$uid" || {
      echo "netbird-network: could not start the client pod that calls the management API" >&2
      return 1
    }
    owner=$(bounded 60 kubectl -n "$NS" exec netbird-api -- curl -sS --fail-with-body -X POST "$api/setup" \
      -H 'Content-Type: application/json' \
      -d '{"email":"owner@smoke.invalid","password":"Smoke-test-only-1!","name":"Smoke Owner","create_pat":true}') || {
      echo "netbird-network: creating the first user failed: $owner" >&2
      return 1
    }
    pat=$(jq -r '.personal_access_token // ""' <<<"$owner")
    [ -n "$pat" ] || {
      echo "netbird-network: creating the first user returned no personal access token" >&2
      return 1
    }
    setup=$(bounded 60 kubectl -n "$NS" exec netbird-api -- curl -sS --fail-with-body -X POST "$api/setup-keys" \
      -H 'Content-Type: application/json' -H "Authorization: Token $pat" \
      -d '{"name":"smoke","type":"reusable","expires_in":86400,"auto_groups":[],"usage_limit":0}') || {
      echo "netbird-network: creating a setup key failed" >&2
      return 1
    }
    setup_key=$(jq -r '.key // ""' <<<"$setup")
    [ -n "$setup_key" ] || {
      echo "netbird-network: the management server returned no setup key" >&2
      return 1
    }
    kubectl -n "$NS" create secret generic netbird-network \
      --from-literal=setup-key="$setup_key" --from-literal=pat="$pat" >/dev/null
    kubectl -n "$NS" delete pod netbird-api --ignore-not-found --wait=false >/dev/null 2>&1 || true
  fi
}

peer() {
  local name=${1:?usage: netbird-network.sh peer <name> [relay] [cut-off-from signal|relay]}
  shift
  local image force=false cut=''
  while [ $# -gt 0 ]; do
    case "$1" in
      relay) force=true ;;
      cut-off-from)
        cut=${2:?cut-off-from needs signal or relay}
        shift
        ;;
      *)
        echo "netbird-network: unknown peer option '$1'" >&2
        return 2
        ;;
    esac
    shift
  done
  case "$cut" in '' | signal | relay) ;; *)
    echo "netbird-network: a peer can be cut off from signal or relay, not '$cut'" >&2
    return 2
    ;;
  esac
  image=${NETBIRD_IMAGE:?NETBIRD_IMAGE must be set (tools.env)}
  if [ -n "$cut" ]; then
    # Only the management server (and the signal server, cut off from the
    # relay), and DNS in any namespace (53, and 5353 for OpenShift's DNS).
    jq -n --arg name "$name" --arg cut "$cut" '{
      apiVersion: "networking.k8s.io/v1", kind: "NetworkPolicy", metadata: { name: ("cut-off-" + $name) },
      spec: { podSelector: { matchLabels: { "netbird-test/peer": $name } }, policyTypes: ["Egress"],
        egress: ([
          { to: [ { podSelector: { matchLabels: { "app.kubernetes.io/name": "netbird-management" } } } ], ports: [ { port: 8080, protocol: "TCP" } ] },
          { to: [ { namespaceSelector: {} } ], ports: [ { port: 53, protocol: "UDP" }, { port: 53, protocol: "TCP" }, { port: 5353, protocol: "UDP" }, { port: 5353, protocol: "TCP" } ] }
        ] + (if $cut == "relay" then
          [ { to: [ { podSelector: { matchLabels: { "app.kubernetes.io/name": "netbird-signal" } } } ], ports: [ { port: 10000, protocol: "TCP" } ] } ]
        else [] end)) } }' | kubectl -n "$NS" apply -f - >/dev/null
  fi
  jq -n --arg name "$name" --arg image "$image" --arg force "$force" --arg cut "$cut" \
    --argjson psc "$(psc)" --argjson sc "$SC" --argjson init "$init_list" '{
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $name, labels: ({ "app.kubernetes.io/name": "netbird-test-peer", "netbird-test/peer": $name }
      + (if $cut == "" then { "stakater.com/no-internet": "true" } else {} end)) },
    spec: {
      restartPolicy: "Always", automountServiceAccountToken: false, terminationGracePeriodSeconds: 5,
      securityContext: $psc, initContainers: $init,
      containers: [ {
        name: "netbird", image: $image, imagePullPolicy: "IfNotPresent",
        env: ([ { name: "NB_MANAGEMENT_URL", value: "http://management:8080" },
               { name: "NB_SETUP_KEY", valueFrom: { secretKeyRef: { name: "netbird-network", key: "setup-key" } } },
               { name: "NB_HOSTNAME", value: $name },
               # Connect to every peer at once: with lazy connections a peer
               # stays Idle until traffic flows.
               { name: "NB_LAZY_CONN", value: "off" } ]
          + (if $force == "true" then [ { name: "NB_FORCE_RELAY", value: "true" } ] else [] end)),
        securityContext: $sc,
        volumeMounts: [ { name: "state", mountPath: "/var/lib/netbird" } ]
      } ],
      volumes: [ { name: "state", emptyDir: {} } ]
    } }' | kubectl -n "$NS" apply -f - >/dev/null
}

case "${1:-}" in
  up) up ;;
  peer)
    shift
    peer "$@"
    ;;
  *)
    echo "usage: netbird-network.sh up | peer <name> [relay] [cut-off-from signal|relay]" >&2
    exit 2
    ;;
esac
