#!/usr/bin/env bats
# Functional test for netbird-crossplane-provider (ADR-010), in bats (story
# T.2, SA-9844). Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once scripts/xpkg-smoke.sh has Crossplane install the package.
#
# Proves the provider does its job, which is to configure a NetBird account
# from Kubernetes resources, against a real NetBird management server: our own
# (NETBIRD_MANAGEMENT_IMAGE in tools.env, the approved digest), run in this
# namespace the way images/netbird-management/smoke/deploy.sh runs it, with
# SQLite and its embedded identity provider, and nothing outside the namespace.
#   - an NbGroup: the provider creates the group in NetBird, and the NbGroup is
#     Synced and Ready with the group's NetBird ID;
#   - an NbSetupKey in that group: the provider creates the key in NetBird,
#     with the group as its auto-group, and writes the key to the connection
#     Secret;
#   - deleting each removes it from NetBird.
# Controls: NetBird knows neither the group nor the key before the provider
# acts, and refuses a wrong token; an NbGroup under a ProviderConfig with a
# wrong token is never Ready and makes no group.
#
# The token is a personal access token NetBird makes when the first user is
# created (POST /api/setup with create_pat, allowed by NB_SETUP_PAT_ENABLED).
# Every name is made up for this test, and the server is made again on every
# run, so a run does not depend on a clean namespace.
#
# This provider's kinds are cluster-scoped (crossplane-runtime v1): the
# ProviderConfigs and the managed resources are not in the namespace. Their
# names carry the namespace, so runs do not meet, and teardown_file deletes
# every one of them. The management API is read from a client pod with curl,
# because it wants a token in a header, which kubectl's pod proxy does not pass.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export SERVER=netbird-management
  export CLIENT=netbird-client
  export API="http://$SERVER.$NS.svc.cluster.local:8080"
  export PROVIDER_LABEL=pkg.crossplane.io/provider=netbird-crossplane-provider
  # Cluster-scoped names, one set per namespace.
  export PC_GOOD="functional-$NS"
  export PC_BAD="functional-wrong-token-$NS"
  export GROUP="functional-group-$NS"
  export KEY="functional-setupkey-$NS"
  export CONTROL="functional-control-$NS"
  export GROUP_NAME=made-by-crossplane
  export KEY_NAME=made-by-crossplane-key
  export CONTROL_NAME=never-made
  local image=${NETBIRD_MANAGEMENT_IMAGE:?NETBIRD_MANAGEMENT_IMAGE must be set (tools.env): the NetBird management server the provider is tested against}
  local uid=${TEST_RUN_AS_USER:-} init_list key

  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"

  kubectl -n "$NS" get pods -l "$PROVIDER_LABEL" -o name 2>/dev/null | grep -q . || {
    echo "no netbird-crossplane-provider pod in namespace $NS" >&2
    return 1
  }

  # The server: one pod and a Service, under restricted pod security, with no
  # route to the internet. Its data is an emptyDir, so a new pod is a new
  # NetBird with no user yet. Geolocation is off: it would download a database.
  key=$(head -c 32 /dev/urandom | base64 | tr -d '\n')
  kubectl -n "$NS" delete pod "$SERVER" --ignore-not-found --wait=true --timeout=90s >/dev/null
  kubectl -n "$NS" delete secret "$SERVER-config" --ignore-not-found >/dev/null
  jq -n --arg key "$key" '{
    Stuns: [],
    Relay: { Addresses: ["rel://relay.functional.invalid:8443"], CredentialsTTL: "24h", Secret: "functional-test-only" },
    Signal: { Proto: "http", URI: "signal.functional.invalid:10000" },
    Datadir: "/var/lib/netbird",
    DataStoreEncryptionKey: $key,
    StoreConfig: { Engine: "sqlite" },
    EmbeddedIdP: { Enabled: true, Issuer: "http://127.0.0.1:8080/oauth2", DashboardRedirectURIs: ["http://127.0.0.1/nb-auth"] }
  }' | kubectl -n "$NS" create secret generic "$SERVER-config" --from-file=management.json=/dev/stdin >/dev/null
  init_list=$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)
  jq -n --arg name "$SERVER" --arg image "$image" --arg uid "$uid" --argjson init "$init_list" '{
    apiVersion: "v1", kind: "List", items: [
      { apiVersion: "v1", kind: "Pod",
        metadata: { name: $name, labels: { "stakater.com/functional": $name, "stakater.com/no-internet": "true" } },
        spec: {
          restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 2,
          securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
            + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
          initContainers: $init,
          containers: [ {
            name: "management", image: $image, imagePullPolicy: "IfNotPresent",
            args: [ "--port", "8080", "--log-file", "console", "--config", "/etc/netbird/management.json",
                    "--datadir", "/var/lib/netbird", "--disable-anonymous-metrics" ],
            env: [ { name: "NB_DISABLE_GEOLOCATION", value: "true" },
                   { name: "NB_SETUP_PAT_ENABLED", value: "true" } ],
            ports: [ { containerPort: 8080 } ],
            securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
            readinessProbe: { httpGet: { path: "/api/instance", port: 8080 }, periodSeconds: 3, failureThreshold: 60 },
            volumeMounts: [ { name: "config", mountPath: "/etc/netbird", readOnly: true },
                            { name: "data", mountPath: "/var/lib/netbird" } ]
          } ],
          volumes: [ { name: "config", secret: { secretName: ($name + "-config") } },
                     { name: "data", emptyDir: {} } ]
        } },
      { apiVersion: "v1", kind: "Service", metadata: { name: $name },
        spec: { selector: { "stakater.com/functional": $name }, ports: [ { port: 8080 } ] } }
    ] }' | kubectl -n "$NS" apply -f - >/dev/null
  kubectl -n "$NS" wait --for=condition=Ready "pod/$SERVER" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    kubectl -n "$NS" logs "$SERVER" --all-containers --tail=20 >&2 || true
    echo "the NetBird management server the provider is tested against did not become Ready" >&2
    return 1
  }
  client_pod "$NS" "$CLIENT" "$uid" || {
    echo "the client pod did not become Ready" >&2
    return 1
  }

  # The first user, and with it the token. Never printed.
  local setup
  setup=$(printf '%s' '{"email":"owner@functional.invalid","password":"Functional-test-only-1!","name":"Functional Owner","create_pat":true,"pat_expire_in":1}' |
    kubectl create --raw "/api/v1/namespaces/$NS/pods/$SERVER:8080/proxy/api/setup" -f -) || {
    echo "NetBird refused to create its first user" >&2
    return 1
  }
  PAT=$(jq -r '.personal_access_token // ""' <<<"$setup")
  [ -n "$PAT" ] || {
    echo "NetBird created its first user but returned no token (NB_SETUP_PAT_ENABLED not honoured?)" >&2
    return 1
  }
  export PAT
  # A token of the right form that NetBird never issued.
  WRONG_PAT="nbp_$(head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 36)"
  export WRONG_PAT
  for s in functional-token:"$PAT" functional-wrong-token:"$WRONG_PAT"; do
    kubectl -n "$NS" delete secret "${s%%:*}" --ignore-not-found >/dev/null
    printf '%s' "${s#*:}" | kubectl -n "$NS" create secret generic "${s%%:*}" --from-file=credentials=/dev/stdin >/dev/null
  done
}

teardown_file() {
  local r
  # The managed resources first (the ProviderConfigs are in use until they
  # are gone). One the provider cannot delete (the control, if a case failed
  # before releasing it) has its finalizer removed: it was never made in NetBird.
  for r in "nbsetupkeys.vpn.netbird.crossplane.io/$KEY" "nbgroups.vpn.netbird.crossplane.io/$GROUP" \
    "nbgroups.vpn.netbird.crossplane.io/$CONTROL"; do
    kubectl delete "$r" --ignore-not-found --timeout=30s >/dev/null 2>&1 ||
      kubectl patch "$r" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
  for r in "$PC_GOOD" "$PC_BAD"; do
    kubectl delete "providerconfigs.netbird.crossplane.io/$r" --ignore-not-found --timeout=30s >/dev/null 2>&1 ||
      kubectl patch "providerconfigs.netbird.crossplane.io/$r" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
  kubectl -n "$NS" delete pod "$CLIENT" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# api <token> <path>: GET the management API from the client pod, with a
# deadline on the exec as well as on curl (SA-10582). Prints the body, then a
# last line with the HTTP status.
api() {
  bounded 30 kubectl -n "$NS" exec "$CLIENT" -- curl -sS -m 10 -w '\n%{http_code}' \
    -H "Authorization: Token $1" -H 'Accept: application/json' "$API/api/$2"
}
# api_ok <path>: the body of a GET with the right token; fails unless 200.
api_ok() {
  local out
  out=$(api "$PAT" "$1") || return 1
  [ "$(tail -n 1 <<<"$out")" = 200 ] || return 1
  sed '$d' <<<"$out"
}
# api_status <path>: the HTTP status of a GET with the right token.
api_status() { api "$PAT" "$1" | tail -n 1; }

# group_id <name> / key_id <name>: NetBird's ID of the group or setup key of
# that name, or nothing. Fails if the API does not answer, so that "no such
# group" is never an unread list.
group_id() {
  local body
  body=$(api_ok groups) || return 1
  jq -er --arg n "$1" '[.[] | select(.name == $n) | .id][0] // ""' <<<"$body"
}
key_id() {
  local body
  body=$(api_ok setup-keys) || return 1
  jq -er --arg n "$1" '[.[] | select(.name == $n and (.revoked | not)) | .id][0] // ""' <<<"$body"
}

# conditions <resource>: its conditions and the provider's last lines, on stderr.
conditions() {
  kubectl get "$1" -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
  kubectl -n "$NS" logs -l "$PROVIDER_LABEL" --tail=15 >&2 || true
}

# wait_for <resource> <condition>...: each condition True within the timeout.
wait_for() {
  local resource=$1 condition
  shift
  for condition in "$@"; do
    kubectl wait "$resource" --for="condition=$condition" --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
      conditions "$resource"
      fail "$resource did not become $condition within ${TIMEOUT}s"
    }
  done
}

# provider_config <name> <secret>: a ProviderConfig for the server in this
# namespace, with the token in that Secret.
provider_config() {
  jq -n --arg name "$1" --arg secret "$2" --arg ns "$NS" --arg api "$API" '{
    apiVersion: "netbird.crossplane.io/v1alpha1", kind: "ProviderConfig",
    metadata: { name: $name },
    spec: { "management-uri": $api, "credentials-type": "token",
      credentials: { source: "Secret", secretRef: { namespace: $ns, name: $secret, key: "credentials" } } } }'
}

# nb_group <object name> <group name> <ProviderConfig>
nb_group() {
  jq -n --arg name "$1" --arg group "$2" --arg pc "$3" '{
    apiVersion: "vpn.netbird.crossplane.io/v1alpha1", kind: "NbGroup",
    metadata: { name: $name },
    spec: { forProvider: { name: $group }, providerConfigRef: { name: $pc } } }'
}

@test "control: NetBird refuses a wrong token, and knows no group or setup key of this test yet" {
  run api "$WRONG_PAT" groups
  assert_success
  run tail -n 1 <<<"$output"
  assert_output 401
  run group_id "$GROUP_NAME"
  assert_success
  assert_output ''
  run group_id "$CONTROL_NAME"
  assert_success
  assert_output ''
  run key_id "$KEY_NAME"
  assert_success
  assert_output ''
}

@test "an NbGroup: the provider created the group in NetBird; the NbGroup is Synced and Ready" {
  # The provider's kinds may be created a while after Crossplane reports it healthy.
  deadline=$(($(date +%s) + TIMEOUT * 2))
  for crd in nbgroups.vpn.netbird.crossplane.io nbsetupkeys.vpn.netbird.crossplane.io providerconfigs.netbird.crossplane.io; do
    until kubectl wait "crd/$crd" --for=condition=Established --timeout=10s >/dev/null 2>&1; do
      [ "$(date +%s)" -lt "$deadline" ] || fail "the provider's kind $crd was not available within $((TIMEOUT * 2))s"
      sleep 3
    done
  done
  { provider_config "$PC_GOOD" functional-token; nb_group "$GROUP" "$GROUP_NAME" "$PC_GOOD"; } | kubectl apply -f - >/dev/null

  wait_for "nbgroups.vpn.netbird.crossplane.io/$GROUP" Synced Ready
  id=$(kubectl get "nbgroups.vpn.netbird.crossplane.io/$GROUP" -o jsonpath='{.status.atProvider.id}')
  [ -n "$id" ] || fail "the NbGroup is Ready but records no NetBird ID"
  run api_ok "groups/$id"
  assert_success
  run jq -r .name <<<"$output"
  assert_output "$GROUP_NAME"
}

@test "an NbSetupKey in that group: the provider created the key in NetBird and wrote it to the connection Secret" {
  group=$(kubectl get "nbgroups.vpn.netbird.crossplane.io/$GROUP" -o jsonpath='{.status.atProvider.id}')
  [ -n "$group" ] || fail "no group to put the setup key in"
  kubectl -n "$NS" delete secret functional-setupkey --ignore-not-found >/dev/null
  jq -n --arg name "$KEY" --arg key "$KEY_NAME" --arg pc "$PC_GOOD" --arg group "$group" --arg ns "$NS" '{
    apiVersion: "vpn.netbird.crossplane.io/v1alpha1", kind: "NbSetupKey",
    metadata: { name: $name },
    spec: {
      forProvider: { name: $key, type: "reusable", expires_in: 86400, usage_limit: 0, auto_groups: [$group],
        ephemeral: false, revoked: false, allow_extra_dns_labels: false },
      providerConfigRef: { name: $pc },
      writeConnectionSecretToRef: { name: "functional-setupkey", namespace: $ns } } }' | kubectl apply -f - >/dev/null

  wait_for "nbsetupkeys.vpn.netbird.crossplane.io/$KEY" Synced Ready
  id=$(kubectl get "nbsetupkeys.vpn.netbird.crossplane.io/$KEY" -o jsonpath='{.status.atProvider.id}')
  [ -n "$id" ] || fail "the NbSetupKey is Ready but records no NetBird ID"
  run api_ok "setup-keys/$id"
  assert_success
  run jq -c '{name, type, revoked, auto_groups}' <<<"$output"
  assert_output "{\"name\":\"$KEY_NAME\",\"type\":\"reusable\",\"revoked\":false,\"auto_groups\":[\"$group\"]}"
  # The key itself, which NetBird shows only once, is in the connection Secret.
  run kubectl -n "$NS" get secret functional-setupkey -o jsonpath='{.data.password}'
  assert_success
  [ -n "$output" ] || fail "the connection Secret holds no setup key"
}

@test "control: an NbGroup under a ProviderConfig with a wrong token is never Ready, and makes no group" {
  { provider_config "$PC_BAD" functional-wrong-token; nb_group "$CONTROL" "$CONTROL_NAME" "$PC_BAD"; } | kubectl apply -f - >/dev/null
  r="nbgroups.vpn.netbird.crossplane.io/$CONTROL"
  # The provider tries, and records the refusal.
  synced_false() { [ "$(kubectl get "$r" -o jsonpath='{.status.conditions[?(@.type=="Synced")].status}')" = False ]; }
  eventually "$TIMEOUT" synced_false || {
    conditions "$r"
    fail "the provider recorded no error for the wrong token within ${TIMEOUT}s"
  }
  # Past more than one retry, it is still not Ready, and NetBird has no such group.
  sleep 20
  run kubectl get "$r" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
  refute_output True
  run group_id "$CONTROL_NAME"
  assert_success
  assert_output ''
}

@test "the control is released once its token is put right: deleted, and still no group in NetBird" {
  r="nbgroups.vpn.netbird.crossplane.io/$CONTROL"
  kubectl delete "$r" --wait=false >/dev/null
  # With the wrong token the provider cannot even look for the group, so it
  # keeps its finalizer. With the right one it finds none and lets go.
  printf '%s' "$PAT" | kubectl -n "$NS" create secret generic functional-wrong-token \
    --from-file=credentials=/dev/stdin --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  kubectl wait "$r" --for=delete --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    conditions "$r"
    fail "the control NbGroup was not deleted within $((TIMEOUT * 2))s of its token being put right"
  }
  run group_id "$CONTROL_NAME"
  assert_success
  assert_output ''
}

@test "deleting the NbSetupKey deleted the key in NetBird" {
  id=$(kubectl get "nbsetupkeys.vpn.netbird.crossplane.io/$KEY" -o jsonpath='{.status.atProvider.id}')
  [ -n "$id" ] || fail "no setup key to delete"
  kubectl delete "nbsetupkeys.vpn.netbird.crossplane.io/$KEY" --timeout="${TIMEOUT}s" >/dev/null ||
    fail "the NbSetupKey was not deleted within ${TIMEOUT}s"
  key_gone() { [ -z "$(key_id "$KEY_NAME")" ]; }
  eventually "$TIMEOUT" key_gone || fail "NetBird still has a valid setup key $KEY_NAME after its NbSetupKey was deleted"
  run api_status "setup-keys/$id"
  refute_output 200
}

@test "deleting the NbGroup deleted the group in NetBird" {
  id=$(kubectl get "nbgroups.vpn.netbird.crossplane.io/$GROUP" -o jsonpath='{.status.atProvider.id}')
  [ -n "$id" ] || fail "no group to delete"
  kubectl delete "nbgroups.vpn.netbird.crossplane.io/$GROUP" --timeout="${TIMEOUT}s" >/dev/null ||
    fail "the NbGroup was not deleted within ${TIMEOUT}s"
  run group_id "$GROUP_NAME"
  assert_success
  assert_output ''
  run api_status "groups/$id"
  refute_output 200
}
