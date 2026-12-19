#!/usr/bin/env bash
# Deploy the NetBird management server for the smoke test (scripts/smoke-test.sh).
#
# It needs a configuration file and a data directory it can write to (its
# SQLite database, keys, the embedded identity provider's state), so it cannot
# use the generic smoke pod. This runs it as one pod named "management" under
# restricted pod security: non-root, a read-only root filesystem, no
# capabilities, the configuration from a Secret and a volume for the data.
#
# The configuration is the smallest one the server starts with: SQLite, the
# embedded identity provider, and addresses of a signal and a relay server
# that do not exist (it only hands them to peers). Geolocation is off, because
# the server would otherwise download a database from the internet at start-up.
#
# Passes when the pod is Ready, which means the server answers /api/instance,
# and has not restarted.
#
# For the upgrade test (functional/upgrade.bats, T.2 step 2): NETBIRD_SMOKE_NAME
# names the pod (default management), its Secret <name>-config and its claim
# <name>-data. A Secret that already exists is kept, so a second pod from
# another image finds the same encryption key with the same data.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
NAME=${NETBIRD_SMOKE_NAME:-management}

# The key that encrypts fields of the database: 32 random bytes, made here and
# used only for this test.
key=$(head -c 32 /dev/urandom | base64 | tr -d '\n')

kubectl -n "$NS" get secret "$NAME-config" >/dev/null 2>&1 ||
  jq -n --arg key "$key" '{
  Stuns: [],
  Relay: { Addresses: ["rel://relay.smoke.invalid:8443"], CredentialsTTL: "24h", Secret: "smoke-test-only" },
  Signal: { Proto: "http", URI: "signal.smoke.invalid:10000" },
  Datadir: "/var/lib/netbird",
  DataStoreEncryptionKey: $key,
  StoreConfig: { Engine: "sqlite" },
  EmbeddedIdP: { Enabled: true, Issuer: "http://127.0.0.1:8080/oauth2", DashboardRedirectURIs: ["http://127.0.0.1/nb-auth"] }
}' | kubectl -n "$NS" create secret generic "$NAME-config" --from-file=management.json=/dev/stdin >/dev/null

# The image starts only once the pod has no route to the internet
# (scripts/smoke-test.sh hands over the init container that waits for that).
init=${TEST_NO_INTERNET_INIT:-}
# The data directory is a volume that outlives the pod, so the functional test
# can stop the server, start it again and ask for what it stored before.
kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $NAME-data
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 1Gi
YAML

jq -n --arg name "$NAME" --arg image "$IMAGE" --arg uid "$uid" --argjson init "$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)" '{
  apiVersion: "v1", kind: "Pod",
  metadata: { name: $name, labels: { "app.kubernetes.io/name": "netbird-management", "stakater.com/no-internet": "true" } },
  spec: {
    restartPolicy: "Never",
    automountServiceAccountToken: false,
    securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
      # fsGroup 0 only with a fixed UID (kind): restricted-v2 on OpenShift refuses
      # it, and gives the pod an fsGroup from the range of the namespace itself.
      + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), fsGroup: 0 } end)),
    initContainers: $init,
    containers: [ {
      name: "management", image: $image, imagePullPolicy: "IfNotPresent",
      args: [ "--port", "8080", "--log-file", "console", "--config", "/etc/netbird/management.json",
              "--datadir", "/var/lib/netbird", "--disable-anonymous-metrics" ],
      env: [ { name: "NB_DISABLE_GEOLOCATION", value: "true" } ],
      ports: [ { containerPort: 8080 } ],
      securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
      readinessProbe: { httpGet: { path: "/api/instance", port: 8080 }, periodSeconds: 3, failureThreshold: 60 },
      volumeMounts: [ { name: "config", mountPath: "/etc/netbird", readOnly: true },
                      { name: "data", mountPath: "/var/lib/netbird" } ]
    } ],
    volumes: [ { name: "config", secret: { secretName: ($name + "-config") } },
               { name: "data", persistentVolumeClaim: { claimName: ($name + "-data") } } ]
  }
}' | kubectl -n "$NS" apply -f - >/dev/null
echo "ok   - pod admitted under restricted pod security"

# Poll, so a container that exits is reported at once and not after the timeout.
deadline=$(($(date +%s) + TIMEOUT * 2))
while :; do
  ready=$(kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  phase=$(kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.status.phase}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  case "$phase" in Failed | Succeeded)
    echo "deploy: the management server exited before becoming ready (phase $phase)" >&2
    kubectl -n "$NS" logs "$NAME" --tail=20 >&2 || true
    exit 1
    ;;
  esac
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "deploy: the management server did not answer /api/instance within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" logs "$NAME" --tail=20 >&2 || true
    exit 1
  fi
  sleep 3
done
echo "ok   - the management server answers /api/instance (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities)"

restarts=$(kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the management server restarted ($restarts)" >&2
  exit 1
}
echo "ok   - no restarts"
