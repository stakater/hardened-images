#!/usr/bin/env bash
# Deploy oauth2-proxy for the smoke test (scripts/smoke-test.sh).
#
# oauth2-proxy reads its OpenID Connect provider's discovery document at
# start-up and guards an upstream, so the generic pod cannot run it alone.
# This runs it the way it is deployed in front of an application:
#   - keycloak: our Keycloak (FACTORY_KEYCLOAK_IMAGE, test-pins.env), a
#     fixture, in development mode (start-dev: an in-memory H2 database under
#     /opt/keycloak/data). It is not pre-augmented, so it builds itself at
#     start into /opt/keycloak/lib/quarkus: an init container from the same
#     image copies that directory into a writable volume first, as
#     images/keycloak/smoke/deploy.sh does. Two realms, "functional" and
#     "other", each with the client "oauth2-proxy" and the user "alice", made
#     with Keycloak's own admin CLI. The functional test logs alice in to the
#     first and uses the second for a token oauth2-proxy must refuse.
#   - oauth2-proxy: the image under test, with the provider "oidc" and the
#     realm "functional" as its issuer, in front of our Prometheus
#     (PROMETHEUS_IMAGE, tools.env) in the same pod, listening on 127.0.0.1
#     only, so nothing outside the pod reaches the upstream except through the
#     proxy. A Deployment (Recreate) and a Service, so the mutation check can
#     replace the proxy and clients reach it by name.
# Restricted pod security, an arbitrary UID, read-only root filesystems, no
# capabilities, no route to the internet. The names, passwords and secrets are
# made up for this test; functional/test.bats uses the same ones. Everything
# is in the namespace, so there is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
KEYCLOAK=${FACTORY_KEYCLOAK_IMAGE:?FACTORY_KEYCLOAK_IMAGE must be set (test-pins.env)}
UPSTREAM=${PROMETHEUS_IMAGE:?PROMETHEUS_IMAGE must be set (tools.env)}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)
ADMIN=functional-admin
ADMIN_PASSWORD=functional-only-password
CLIENT_SECRET=functional-only-client-secret
USER_PASSWORD=functional-only-alice-password

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done

pod_security() { # the pod-level security context, with the UID on kind only
  jq -n --arg uid "$uid" '{ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
    + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), fsGroup: 0 } end)'
}

# 1. The provider.
jq -n --arg image "$KEYCLOAK" --arg admin "$ADMIN" --arg adminpw "$ADMIN_PASSWORD" --argjson sec "$(pod_security)" '
  { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } as $csec
  | { apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "Pod",
    metadata: { name: "keycloak", labels: { "stakater.com/functional": "keycloak", "stakater.com/no-internet": "true" } },
    spec: {
      automountServiceAccountToken: false, securityContext: $sec,
      initContainers: [ {
        name: "lib-quarkus", image: $image, command: [ "/bin/sh", "-c", "cp -R /opt/keycloak/lib/quarkus/. /work/" ],
        securityContext: $csec, volumeMounts: [ { name: "lib-quarkus", mountPath: "/work" } ]
      } ],
      containers: [ {
        name: "keycloak", image: $image, imagePullPolicy: "IfNotPresent",
        args: [ "start-dev", "--health-enabled=true" ],
        env: [ { name: "KC_BOOTSTRAP_ADMIN_USERNAME", value: $admin },
               { name: "KC_BOOTSTRAP_ADMIN_PASSWORD", value: $adminpw } ],
        ports: [ { containerPort: 8080 }, { containerPort: 9000 } ],
        securityContext: $csec,
        readinessProbe: { httpGet: { path: "/health/ready", port: 9000 }, periodSeconds: 5, failureThreshold: 120 },
        volumeMounts: [ { name: "data", mountPath: "/opt/keycloak/data" },
                        { name: "lib-quarkus", mountPath: "/opt/keycloak/lib/quarkus" },
                        { name: "tmp", mountPath: "/tmp" } ]
      } ],
      volumes: [ { name: "data", emptyDir: {} }, { name: "lib-quarkus", emptyDir: {} }, { name: "tmp", emptyDir: {} } ]
    } },
  { apiVersion: "v1", kind: "Service", metadata: { name: "keycloak" },
    spec: { selector: { "stakater.com/functional": "keycloak" }, ports: [ { name: "http", port: 8080 } ] } }
] }' | kubectl -n "$NS" apply -f - >/dev/null
if ! kubectl -n "$NS" wait --for=condition=Ready pod/keycloak --timeout="$((TIMEOUT * 5))s" >/dev/null 2>&1; then
  echo "deploy: Keycloak (the provider, a fixture) did not become ready within $((TIMEOUT * 5))s" >&2
  kubectl -n "$NS" logs keycloak --tail=30 >&2 || true
  exit 1
fi
echo "ok   - Keycloak (fixture) is ready"

# The realms, each with the client and the user.
kc() { kubectl -n "$NS" exec keycloak -- /opt/keycloak/bin/kcadm.sh "$@" --config /tmp/kcadm.config; }
kc config credentials --server http://localhost:8080 --realm master --user "$ADMIN" --password "$ADMIN_PASSWORD" >/dev/null
for realm in functional other; do
  kc create realms -s realm="$realm" -s enabled=true >/dev/null
  kc create clients -r "$realm" -s clientId=oauth2-proxy -s secret="$CLIENT_SECRET" -s publicClient=false \
    -s standardFlowEnabled=true -s directAccessGrantsEnabled=true -s 'redirectUris=["http://oauth2-proxy:4180/oauth2/callback"]' >/dev/null
  kc create users -r "$realm" -s username=alice -s enabled=true -s email=alice@functional.invalid -s emailVerified=true \
    -s firstName=Alice -s lastName=Functional >/dev/null
  kc set-password -r "$realm" --username alice --new-password "$USER_PASSWORD" >/dev/null
done
echo "ok   - realms functional and other, each with the client oauth2-proxy and the user alice"

# 2. The proxy, in front of its upstream.
jq -n --arg image "$IMAGE" --arg upstream "$UPSTREAM" --arg secret "$CLIENT_SECRET" \
  --argjson sec "$(pod_security)" --argjson init "$init_list" '
  { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } as $csec
  | { apiVersion: "v1", kind: "List", items: [
  { apiVersion: "apps/v1", kind: "Deployment", metadata: { name: "oauth2-proxy" },
    spec: {
      replicas: 1, strategy: { type: "Recreate" },
      selector: { matchLabels: { "app.kubernetes.io/name": "oauth2-proxy" } },
      template: {
        metadata: { labels: { "app.kubernetes.io/name": "oauth2-proxy", "stakater.com/no-internet": "true" } },
        spec: {
          automountServiceAccountToken: false, terminationGracePeriodSeconds: 5,
          securityContext: $sec,
          initContainers: $init,
          containers: [
            { name: "oauth2-proxy", image: $image, imagePullPolicy: "IfNotPresent",
              args: [ "--http-address=0.0.0.0:4180", "--provider=oidc",
                      "--oidc-issuer-url=http://keycloak:8080/realms/functional", "--client-id=oauth2-proxy",
                      "--redirect-url=http://oauth2-proxy:4180/oauth2/callback",
                      "--upstream=http://127.0.0.1:9090/", "--email-domain=*", "--cookie-secure=false",
                      "--skip-provider-button=true", "--skip-jwt-bearer-tokens=true" ],
              env: [ { name: "OAUTH2_PROXY_CLIENT_SECRET", value: $secret },
                     { name: "OAUTH2_PROXY_COOKIE_SECRET", value: "functional-only-cookie-secret-32" } ],
              ports: [ { name: "http", containerPort: 4180 } ],
              securityContext: $csec,
              readinessProbe: { httpGet: { path: "/ready", port: 4180 }, periodSeconds: 2, failureThreshold: 60 } },
            { name: "upstream", image: $upstream, imagePullPolicy: "IfNotPresent",
              args: [ "--config.file=/dev/null", "--storage.tsdb.path=/prometheus", "--web.listen-address=127.0.0.1:9090" ],
              securityContext: $csec,
              volumeMounts: [ { name: "data", mountPath: "/prometheus" } ] }
          ],
          volumes: [ { name: "data", emptyDir: {} } ]
        }
      }
    } },
  { apiVersion: "v1", kind: "Service", metadata: { name: "oauth2-proxy" },
    spec: { selector: { "app.kubernetes.io/name": "oauth2-proxy" },
            ports: [ { name: "http", port: 4180, targetPort: "http" } ] } }
] }' | kubectl -n "$NS" apply -f - >/dev/null

if ! kubectl -n "$NS" rollout status deployment/oauth2-proxy --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
  echo "deploy: oauth2-proxy did not become ready within $((TIMEOUT * 2))s" >&2
  kubectl -n "$NS" describe pods -l app.kubernetes.io/name=oauth2-proxy | tail -20 >&2 || true
  kubectl -n "$NS" logs deployment/oauth2-proxy --all-containers --tail=15 >&2 || true
  exit 1
fi
echo "ok   - oauth2-proxy is Ready in front of its upstream, with Keycloak as its provider (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
