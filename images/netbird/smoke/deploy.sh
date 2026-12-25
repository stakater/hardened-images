#!/usr/bin/env bash
# Deploy the NetBird client for the smoke test (scripts/smoke-test.sh).
#
# The client is not a server: it has nothing to probe on its own, and what it
# does is join a NetBird network. So this starts a small one in the namespace,
# from our own published servers (tools.env): the management server
# (NETBIRD_MANAGEMENT_IMAGE) and the signal server (NETBIRD_SIGNAL_IMAGE), each
# as one pod with a Service. No relay and no STUN server: the peers are pods of
# one cluster and reach each other directly. Then it runs the client under test
# as a Deployment named netbird (Recreate, so the mutation check can replace
# its image in place), registered with a setup key.
#
# The management server runs as smoke/deploy.sh of images/netbird-management
# runs it (SQLite, the embedded identity provider, geolocation off), plus
# NB_SETUP_PAT_ENABLED=true: creating the first user then also returns a
# personal access token, which is used once to make the setup key. Both are
# made here, for this test only, and kept in the Secret netbird-network
# (keys setup-key, pat), so a second deploy into the same namespace finds the
# same network.
#
# Everything runs under restricted pod security: non-root, a read-only root
# filesystem, no capabilities, no route to the internet. The client runs in
# userspace mode (upstream's rootless settings, kept in the image), so it needs
# no TUN device. Its state directory is an emptyDir.
#
# Passes when the client is Ready, which is 'netbird status --check startup':
# it is connected to the management server and to the signal server.
# Everything is in the namespace, so there is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
MANAGEMENT=${NETBIRD_MANAGEMENT_IMAGE:?NETBIRD_MANAGEMENT_IMAGE must be set (tools.env)}
SIGNAL=${NETBIRD_SIGNAL_IMAGE:?NETBIRD_SIGNAL_IMAGE must be set (test-pins.env)}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
# shellcheck source=scripts/functional-lib.sh
. "$(dirname "$0")/../../../scripts/functional-lib.sh"

# The management server's configuration: as images/netbird-management's
# smoke test, with the signal server of this namespace and no relay.
key=$(head -c 32 /dev/urandom | base64 | tr -d '\n')
kubectl -n "$NS" get secret netbird-management-config >/dev/null 2>&1 ||
  jq -n --arg key "$key" '{
  Stuns: [],
  Signal: { Proto: "http", URI: "signal:10000" },
  Datadir: "/var/lib/netbird",
  DataStoreEncryptionKey: $key,
  StoreConfig: { Engine: "sqlite" },
  EmbeddedIdP: { Enabled: true, Issuer: "http://management:8080/oauth2", DashboardRedirectURIs: ["http://127.0.0.1/nb-auth"] }
}' | kubectl -n "$NS" create secret generic netbird-management-config --from-file=management.json=/dev/stdin >/dev/null

jq -n --arg mgmt "$MANAGEMENT" --arg signal "$SIGNAL" --arg uid "$uid" --argjson init "$init_list" '
  { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } as $sc
  | ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
      + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)) as $psc
  | def server($name; $image; $args; $env; $port; $probe; $mounts; $volumes):
      { apiVersion: "v1", kind: "Pod",
        metadata: { name: ("netbird-" + $name), labels: { "app.kubernetes.io/name": ("netbird-" + $name), "stakater.com/no-internet": "true" } },
        spec: { restartPolicy: "Always", automountServiceAccountToken: false, securityContext: $psc,
          initContainers: $init,
          containers: [ { name: $name, image: $image, imagePullPolicy: "IfNotPresent", args: $args, env: $env,
            ports: [ { containerPort: $port } ], securityContext: $sc, readinessProbe: $probe,
            volumeMounts: $mounts } ],
          volumes: $volumes } };
  { apiVersion: "v1", kind: "List", items: [
    server("management"; $mgmt;
      [ "--port", "8080", "--log-file", "console", "--config", "/etc/netbird/management.json",
        "--datadir", "/var/lib/netbird", "--disable-anonymous-metrics" ];
      [ { name: "NB_DISABLE_GEOLOCATION", value: "true" }, { name: "NB_SETUP_PAT_ENABLED", value: "true" } ];
      8080;
      { httpGet: { path: "/api/instance", port: 8080 }, periodSeconds: 3, failureThreshold: 60 };
      [ { name: "config", mountPath: "/etc/netbird", readOnly: true }, { name: "data", mountPath: "/var/lib/netbird" } ];
      [ { name: "config", secret: { secretName: "netbird-management-config" } }, { name: "data", emptyDir: {} } ]),
    server("signal"; $signal;
      [ "--log-file", "console" ]; []; 10000;
      { httpGet: { path: "/metrics", port: 9090 }, periodSeconds: 3, failureThreshold: 60 };
      [ { name: "data", mountPath: "/var/lib/netbird" } ];
      [ { name: "data", emptyDir: {} } ]),
    { apiVersion: "v1", kind: "Service", metadata: { name: "management" },
      spec: { selector: { "app.kubernetes.io/name": "netbird-management" }, ports: [ { name: "http", port: 8080, targetPort: 8080 } ] } },
    { apiVersion: "v1", kind: "Service", metadata: { name: "signal" },
      spec: { selector: { "app.kubernetes.io/name": "netbird-signal" }, ports: [ { name: "grpc", port: 10000, targetPort: 10000 } ] } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null

for server in management signal; do
  kubectl -n "$NS" wait --for=condition=Ready "pod/netbird-$server" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    echo "deploy: the NetBird $server server did not become Ready within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" logs "netbird-$server" --tail=20 >&2 || true
    exit 1
  }
done
echo "ok   - a NetBird network is up in the namespace: our management and signal servers"

# The first user, its personal access token, and a setup key the peers of the
# tests register with. Made once per namespace.
if ! kubectl -n "$NS" get secret netbird-network >/dev/null 2>&1; then
  client_pod "$NS" netbird-api "$uid" || {
    echo "deploy: could not start the client pod that calls the management API" >&2
    exit 1
  }
  api="http://management:8080/api"
  owner=$(bounded 60 kubectl -n "$NS" exec netbird-api -- curl -sS --fail-with-body -X POST "$api/setup" \
    -H 'Content-Type: application/json' \
    -d '{"email":"owner@smoke.invalid","password":"Smoke-test-only-1!","name":"Smoke Owner","create_pat":true}') || {
    echo "deploy: creating the first user failed: $owner" >&2
    exit 1
  }
  pat=$(jq -r '.personal_access_token // ""' <<<"$owner")
  [ -n "$pat" ] || {
    echo "deploy: creating the first user returned no personal access token" >&2
    exit 1
  }
  setup=$(bounded 60 kubectl -n "$NS" exec netbird-api -- curl -sS --fail-with-body -X POST "$api/setup-keys" \
    -H 'Content-Type: application/json' -H "Authorization: Token $pat" \
    -d '{"name":"smoke","type":"reusable","expires_in":86400,"auto_groups":[],"usage_limit":0}') || {
    echo "deploy: creating a setup key failed" >&2
    exit 1
  }
  setup_key=$(jq -r '.key // ""' <<<"$setup")
  [ -n "$setup_key" ] || {
    echo "deploy: the management server returned no setup key" >&2
    exit 1
  }
  kubectl -n "$NS" create secret generic netbird-network \
    --from-literal=setup-key="$setup_key" --from-literal=pat="$pat" >/dev/null
  kubectl -n "$NS" delete pod netbird-api --ignore-not-found --wait=false >/dev/null 2>&1 || true
fi
echo "ok   - a setup key for this network, made through the management API"

# The client under test, a peer of that network.
jq -n --arg image "$IMAGE" --arg uid "$uid" --argjson init "$init_list" '{
  apiVersion: "apps/v1", kind: "Deployment", metadata: { name: "netbird" },
  spec: {
    replicas: 1, strategy: { type: "Recreate" },
    selector: { matchLabels: { "app.kubernetes.io/name": "netbird" } },
    template: {
      metadata: { labels: { "app.kubernetes.io/name": "netbird", "stakater.com/no-internet": "true" } },
      spec: {
        automountServiceAccountToken: false, terminationGracePeriodSeconds: 5,
        securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
        initContainers: $init,
        containers: [ {
          name: "netbird", image: $image, imagePullPolicy: "IfNotPresent",
          env: [ { name: "NB_MANAGEMENT_URL", value: "http://management:8080" },
                 { name: "NB_SETUP_KEY", valueFrom: { secretKeyRef: { name: "netbird-network", key: "setup-key" } } },
                 { name: "NB_HOSTNAME", value: "smoke-peer" },
                 # Connect to every peer at once. The management server turns
                 # lazy connections on, and then a peer stays Idle until
                 # traffic flows; the functional test needs the connection.
                 { name: "NB_LAZY_CONN", value: "off" } ],
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
          readinessProbe: { exec: { command: [ "/usr/local/bin/netbird", "status", "--check", "startup" ] },
                            periodSeconds: 3, timeoutSeconds: 10, failureThreshold: 60 },
          volumeMounts: [ { name: "state", mountPath: "/var/lib/netbird" } ]
        } ],
        volumes: [ { name: "state", emptyDir: {} } ]
      }
    }
  } }' | kubectl -n "$NS" apply -f - >/dev/null
echo "ok   - client admitted under restricted pod security"

if ! kubectl -n "$NS" rollout status deployment/netbird --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
  echo "deploy: the client did not connect to the management and signal servers within $((TIMEOUT * 2))s" >&2
  kubectl -n "$NS" describe pods -l app.kubernetes.io/name=netbird | tail -20 >&2 || true
  kubectl -n "$NS" logs deployment/netbird --tail=30 >&2 || true
  exit 1
fi
echo "ok   - the client is connected to the management and signal servers (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no TUN device, no route to the internet)"
