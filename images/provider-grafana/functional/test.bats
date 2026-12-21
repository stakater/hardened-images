#!/usr/bin/env bats
# Functional test for provider-grafana (ADR-010, docs/planning/t1-proven-images.md),
# in bats (story T.2, SA-9844).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once scripts/xpkg-smoke.sh has Crossplane install the package.
#
# Proves the provider does its job, which is to configure a Grafana server
# from Kubernetes resources. A Grafana (GRAFANA_IMAGE in tools.env, upstream's
# own image) runs in this namespace, and a client pod (UBI minimal, which has
# curl) asks Grafana's API what it holds, with the administrator's login:
#   - given a Folder, the provider creates it: Grafana itself returns the
#     folder, with the title asked for, and the Folder is Synced and Ready;
#   - when the Folder is deleted, the provider deletes it in Grafana.
# Controls: Grafana does not know the folder before the Folder exists; and a
# Folder under a ProviderConfig with a wrong login (a user Grafana does not have) is never made: it
# reports Synced=False, never Ready, and Grafana never has it.
#
# The administrator's name and passwords are made up for this test.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export ADMIN=functional-admin
  export PASSWORD=functional-only-password
  export FOLDER_UID=made-by-provider
  export DENIED_UID=never-made
  export RESOURCE=folders.oss.grafana.m.crossplane.io/functional
  export DENIED=folders.oss.grafana.m.crossplane.io/functional-denied
  local image=${GRAFANA_IMAGE:?GRAFANA_IMAGE must be set (tools.env): the Grafana the provider is tested against}
  local uid=${TEST_RUN_AS_USER:-}

  kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-grafana -o name 2>/dev/null | grep -q . || {
    echo "no provider-grafana pod in namespace $NS" >&2
    return 1
  }

  # The server: one pod and a Service, under restricted pod security. It is a
  # fixture, not the image under test. Its data and logs go to emptyDirs, and
  # everything that would reach the internet (usage reports, update checks,
  # plugin installs, news) is off: the test namespace has no route out.
  jq -n --arg image "$image" --arg uid "$uid" --arg admin "$ADMIN" --arg password "$PASSWORD" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Pod",
      metadata: { name: "grafana", labels: { "stakater.com/functional": "grafana" } },
      spec: {
        automountServiceAccountToken: false,
        securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
        containers: [ {
          name: "grafana", image: $image,
          env: [ { name: "GF_SECURITY_ADMIN_USER", value: $admin },
                 { name: "GF_SECURITY_ADMIN_PASSWORD", value: $password },
                 { name: "GF_LOG_MODE", value: "console" },
                 { name: "GF_ANALYTICS_REPORTING_ENABLED", value: "false" },
                 { name: "GF_ANALYTICS_CHECK_FOR_UPDATES", value: "false" },
                 { name: "GF_ANALYTICS_CHECK_FOR_PLUGIN_UPDATES", value: "false" },
                 { name: "GF_PLUGINS_PREINSTALL_DISABLED", value: "true" },
                 { name: "GF_NEWS_NEWS_FEED_ENABLED", value: "false" },
                 # The wrong-login control makes the provider fail to log in
                 # again and again; Grafana would then lock that user name
                 # for minutes, and the test runs twice in a row.
                 { name: "GF_SECURITY_DISABLE_BRUTE_FORCE_LOGIN_PROTECTION", value: "true" } ],
          ports: [ { containerPort: 3000 } ],
          volumeMounts: [ { name: "data", mountPath: "/var/lib/grafana" },
                          { name: "logs", mountPath: "/var/log/grafana" } ],
          securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: ["ALL"] } },
          readinessProbe: { httpGet: { path: "/api/health", port: 3000 }, periodSeconds: 3, failureThreshold: 60 }
        } ],
        volumes: [ { name: "data", emptyDir: {} }, { name: "logs", emptyDir: {} } ]
      } },
    { apiVersion: "v1", kind: "Service", metadata: { name: "grafana" },
      spec: { selector: { "stakater.com/functional": "grafana" }, ports: [ { port: 3000 } ] } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null
  kubectl -n "$NS" wait --for=condition=Ready pod/grafana --timeout="$((TIMEOUT * 4))s" >/dev/null 2>&1 || {
    echo "the Grafana server the provider is tested against did not start within $((TIMEOUT * 4))s" >&2
    kubectl -n "$NS" logs grafana --tail=20 >&2 || true
    return 1
  }

  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" grafana-client "$uid" || {
    echo "the client pod (UBI_MINIMAL_IMAGE) did not start" >&2
    return 1
  }
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# api <path>: what Grafana's API answers, as the administrator; fails on any
# status but 2xx, or if Grafana does not answer. kubectl exec has no deadline
# of its own (SA-10582): bounded gives it one.
api() {
  bounded 30 kubectl -n "$NS" exec grafana-client -- \
    curl -sf -m 20 -u "$ADMIN:$PASSWORD" "http://grafana:3000$1" 2>/dev/null
}
# folder_title <uid>: the folder's title as Grafana reports it; fails if
# Grafana does not know the folder.
folder_title() { api "/api/folders/$1" | jq -er '.title'; }
# login: the name Grafana says the administrator's login belongs to.
login() { api /api/user | jq -er '.login'; }
# Grafana answers, and does not know the folder <uid>.
folder_gone() { api /api/health >/dev/null && ! api "/api/folders/$1" >/dev/null; }

# wait_crds: a provider with hundreds of resource kinds has its CRDs created a
# while after Crossplane reports it healthy. Wait for the ones this test uses.
wait_crds() {
  local deadline=$(($(date +%s) + TIMEOUT * 3)) crd
  for crd in folders.oss.grafana.m.crossplane.io providerconfigs.grafana.m.crossplane.io; do
    until kubectl wait "crd/$crd" --for=condition=Established --timeout=10s >/dev/null 2>&1; do
      [ "$(date +%s)" -lt "$deadline" ] || return 1
      sleep 3
    done
  done
}

# config <name> <user:password> <folder resource name> <folder uid>: a Secret with
# Grafana's address and a login, a ProviderConfig that reads it, and a Folder
# under that ProviderConfig.
config() {
  jq -n --arg ns "$NS" --arg name "$1" --arg auth "$2" --arg folder "$3" --arg uid "$4" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Secret", metadata: { name: ("functional-grafana-" + $name), namespace: $ns },
      stringData: { credentials: ({ url: ("http://grafana." + $ns + ".svc:3000"), auth: $auth } | tojson) } },
    { apiVersion: "grafana.m.crossplane.io/v1beta1", kind: "ProviderConfig",
      metadata: { name: $name, namespace: $ns },
      spec: { credentials: { source: "Secret",
        secretRef: { namespace: $ns, name: ("functional-grafana-" + $name), key: "credentials" } } } },
    { apiVersion: "oss.grafana.m.crossplane.io/v1alpha1", kind: "Folder",
      metadata: { name: $folder, namespace: $ns },
      spec: {
        providerConfigRef: { name: $name, kind: "ProviderConfig" },
        forProvider: { uid: $uid, title: "Made by provider-grafana" } } }
  ] }' | kubectl apply -f - >/dev/null
}

# conditions <resource>: its conditions, one per line, for a failure message.
conditions() {
  kubectl -n "$NS" get "$1" -o json 2>/dev/null |
    jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
}

@test "control: Grafana answers its administrator and does not know the folder 'made-by-provider' yet" {
  run folder_title "$FOLDER_UID"
  assert_failure
  # Without this, the control above means nothing: the login works.
  run login
  assert_success
  assert_output "$ADMIN"
}

@test "the provider created the folder: Grafana returns 'made-by-provider' with its title; the Folder is Synced and Ready" {
  wait_crds || fail "the provider's Folder and ProviderConfig kinds were not available within $((TIMEOUT * 3))s"
  config functional "$ADMIN:$PASSWORD" functional "$FOLDER_UID"

  for condition in Synced Ready; do
    kubectl -n "$NS" wait "$RESOURCE" --for="condition=$condition" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
      conditions "$RESOURCE"
      kubectl -n "$NS" logs -l pkg.crossplane.io/provider=provider-grafana --tail=15 >&2 || true
      fail "the Folder did not become $condition within $((TIMEOUT * 2))s"
    }
  done
  run folder_title "$FOLDER_UID"
  assert_success
  assert_output "Made by provider-grafana"
}

@test "deleting the Folder deleted the folder in Grafana" {
  kubectl -n "$NS" delete "$RESOURCE" --timeout="$((TIMEOUT * 2))s" >/dev/null
  eventually "$TIMEOUT" folder_gone "$FOLDER_UID" ||
    fail "Grafana still has the folder (or no longer answers) ${TIMEOUT}s after its Folder was deleted"
}

@test "control: a Folder under a ProviderConfig with a wrong login is never made, and never Ready" {
  wait_crds || fail "the provider's Folder and ProviderConfig kinds were not available within $((TIMEOUT * 3))s"
  # A user Grafana does not have, so that the administrator's own login is
  # never the one refused.
  config wrong-password not-a-user:not-the-password functional-denied "$DENIED_UID"

  # The provider tried and was refused: Synced=False. A provider that did
  # nothing would never say so.
  kubectl -n "$NS" wait "$DENIED" --for=condition=Synced=False --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    conditions "$DENIED"
    fail "the Folder with a wrong login did not report Synced=False within $((TIMEOUT * 2))s"
  }
  run kubectl -n "$NS" get "$DENIED" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
  refute_output True
  run folder_gone "$DENIED_UID"
  assert_success

  # Clean up without ever making it: delete the Folder first, then give its
  # ProviderConfig the administrator's login, so the provider can see the folder
  # does not exist and let the Folder go.
  kubectl -n "$NS" delete "$DENIED" --wait=false >/dev/null
  jq -n --arg ns "$NS" --arg auth "$ADMIN:$PASSWORD" '{ apiVersion: "v1", kind: "Secret",
    metadata: { name: "functional-grafana-wrong-password", namespace: $ns },
    stringData: { credentials: ({ url: ("http://grafana." + $ns + ".svc:3000"), auth: $auth } | tojson) } }' |
    kubectl apply -f - >/dev/null
  kubectl -n "$NS" wait "$DENIED" --for=delete --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    conditions "$DENIED"
    fail "the Folder with a wrong login was not deleted within $((TIMEOUT * 2))s"
  }
  run folder_gone "$DENIED_UID"
  assert_success
}
