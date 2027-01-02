#!/usr/bin/env bats
# Functional test for provider-upjet-harbor (ADR-010), in bats (story T.2).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once scripts/xpkg-smoke.sh has Crossplane install the package.
#
# Proves the provider does its job, which is to configure a Harbor from
# Kubernetes resources, against a real Harbor in this namespace, with no
# route to the internet. Harbor is deployed the way the Harbor images' own
# smoke test deploys it (images/harbor-core/smoke/deploy.sh: upstream's
# chart, pinned by checksum, against our PostgreSQL 17 and our Valkey, under
# restricted pod security), with our published harbor-core
# (HARBOR_PUBLISHED_CORE_IMAGE, test-pins.env) as its core: the core serves
# the API the provider calls. Then:
#   - given a Project, the provider makes the project: Harbor's API shows it
#     private, with the 1 GiB storage quota and no scan on push asked for, and
#     the Project is Synced and Ready;
#   - given a robot Account on that project (its project by reference to the
#     Project), the provider makes the robot account: Harbor's API shows it
#     at project level, with the name, description, duration and permissions
#     asked for; the secret the provider writes to the Account's connection
#     Secret logs in to Harbor's token service and is granted push and pull
#     on the project;
#   - when the Account and the Project are deleted, the provider deletes the
#     robot account and the project in Harbor.
# Controls: Harbor knows neither before the provider acts; a wrong robot
# secret is granted nothing by the token service; and a Project under a
# ProviderConfig with a wrong password is never made: Harbor refuses the
# provider, the Project reports Synced=False, never Ready.
#
# Harbor's admin password is deploy.sh's, made up for the test; nothing
# outside the namespace reaches this Harbor. Every name is fixed, in the
# namespace, and deleted by the test, so a second run passes too; Harbor is
# deployed once and reused by later runs.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export ROOT="$BATS_TEST_DIRNAME/../../.."
  export CORE=http://harbor-core
  export ADMIN=admin:stack-test-only-admin
  export HARBOR_URL="http://harbor-core.$NS.svc.cluster.local"
  export PROJECT_NAME=made-by-provider
  export ROBOT_NAME=functional-robot
  export PROJECT=projects.harbor.m.crossplane.io/functional
  export ROBOT=accounts.robot.harbor.m.crossplane.io/functional
  export DENIED=projects.harbor.m.crossplane.io/functional-denied
  export PROVIDER_LABEL=pkg.crossplane.io/provider=provider-upjet-harbor
  # The wrong-password control ends by giving its ProviderConfig the right
  # password, so that its Project can go; a new name per run keeps one run's
  # ProviderConfig from being another's.
  RUN=$(date +%s)
  export RUN
  export DENIED_CONFIG="wrong-password-$RUN"

  kubectl -n "$NS" get pods -l "$PROVIDER_LABEL" -o name 2>/dev/null | grep -q . || {
    echo "no provider-upjet-harbor pod in namespace $NS" >&2
    return 1
  }
  # Harbor: deployed by the first run; a later run (the second run, the
  # mutation check) finds it up and reuses it.
  if ! kubectl -n "$NS" wait --for=condition=Available deployment/harbor-core --timeout=5s >/dev/null 2>&1; then
    TEST_IMAGE=${HARBOR_PUBLISHED_CORE_IMAGE:?HARBOR_PUBLISHED_CORE_IMAGE must be set (test-pins.env)} \
      HARBOR_COMPONENT=core "$ROOT/images/harbor-core/smoke/deploy.sh" >&2 || {
      echo "the Harbor the provider is tested against did not come up" >&2
      return 1
    }
  fi
  # shellcheck source=scripts/functional-lib.sh
  . "$ROOT/scripts/functional-lib.sh"
  client_pod "$NS" harbor-client "${TEST_RUN_AS_USER:-}" "${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}" || {
    echo "the client pod did not start" >&2
    return 1
  }
}

teardown_file() {
  kubectl -n "$NS" delete pod harbor-client --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# api <user:password> <method> <path>: Harbor's API through the core's
# Service, from the client pod. Prints the body, then the status on its own
# last line.
api() {
  bounded "$((TIMEOUT + 15))" kubectl -n "$NS" exec harbor-client -- curl -sS --max-time 20 -u "$1" \
    -X "$2" -w '\n%{http_code}' "$CORE$3"
}
status_of() { tail -n 1 <<<"$1"; }
body_of() { sed '$d' <<<"$1"; }
# admin_get <path>: the body of an admin GET that answered 200; fails otherwise.
admin_get() {
  local out
  out=$(api "$ADMIN" GET "$1") || return 1
  [ "$(status_of "$out")" = 200 ] || return 1
  body_of "$out"
}
# harbor_healthy: Harbor's core reports itself and every part healthy.
harbor_healthy() { admin_get /api/v2.0/health | jq -e '.status == "healthy"' >/dev/null; }
# http_status <path> [user:password]: only the status of a GET.
http_status() { status_of "$(api "${2:-$ADMIN}" GET "$1")"; }

# conditions <resource>: its conditions and the provider's last lines, on stderr.
conditions() {
  kubectl -n "$NS" get "$1" -o json 2>/dev/null |
    jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
  kubectl -n "$NS" logs -l "$PROVIDER_LABEL" --tail=15 >&2 || true
}

# wait_crds: a provider's CRDs are created a while after Crossplane reports it
# healthy. Wait for the ones this test uses.
wait_crds() {
  local deadline=$(($(date +%s) + TIMEOUT * 3)) crd
  for crd in projects.harbor.m.crossplane.io accounts.robot.harbor.m.crossplane.io providerconfigs.harbor.m.crossplane.io; do
    until kubectl wait "crd/$crd" --for=condition=Established --timeout=10s >/dev/null 2>&1; do
      [ "$(date +%s)" -lt "$deadline" ] || return 1
      sleep 3
    done
  done
}

# provider_config <name> <password>: a Secret with the admin's login and a
# ProviderConfig that reads it and points at the Harbor in this namespace.
provider_config() {
  jq -n --arg ns "$NS" --arg name "$1" --arg password "$2" --arg url "$HARBOR_URL" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Secret", metadata: { name: ("functional-harbor-" + $name), namespace: $ns },
      stringData: { credentials: ({ username: "admin", password: $password } | tojson) } },
    { apiVersion: "harbor.m.crossplane.io/v1beta1", kind: "ProviderConfig",
      metadata: { name: $name, namespace: $ns },
      spec: { url: $url, credentials: { source: "Secret",
        secretRef: { namespace: $ns, name: ("functional-harbor-" + $name), key: "credentials" } } } }
  ] }' | kubectl apply -f - >/dev/null
}

# project <resource name> <ProviderConfig> <project name>: a Project.
project() {
  jq -n --arg ns "$NS" --arg name "$1" --arg config "$2" --arg project "$3" '{
    apiVersion: "harbor.m.crossplane.io/v1alpha1", kind: "Project",
    metadata: { name: $name, namespace: $ns },
    spec: { providerConfigRef: { name: $config, kind: "ProviderConfig" },
      forProvider: { name: $project, public: false, storageQuota: 1, vulnerabilityScanning: false } } }' |
    kubectl apply -f - >/dev/null
}

wait_for() { # <resource> <condition>
  kubectl -n "$NS" wait "$1" --for="condition=$2" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    conditions "$1"
    fail "$1 did not become $2 within $((TIMEOUT * 2))s"
  }
}

# Harbor answers 404 for the project, or for the robot account of <id>.
project_gone() { [ "$(http_status "/api/v2.0/projects/$1")" = 404 ]; }
robot_gone() { [ "$(http_status "/api/v2.0/robots/$1")" = 404 ]; }

# token <user:password>: the registry token Harbor's token service gives that
# login for push and pull on a repository of the project, or its status.
token() {
  api "$1" GET "/service/token?service=harbor-registry&scope=repository:$PROJECT_NAME/probe:pull,push"
}
# granted <token response>: the actions the token grants, sorted, comma-separated.
granted() {
  local jwt payload
  jwt=$(body_of "$1" | jq -r '.token // empty')
  [ -n "$jwt" ] || return 1
  payload=$(cut -d. -f2 <<<"$jwt" | tr '_-' '/+')
  while [ $((${#payload} % 4)) -ne 0 ]; do payload="$payload="; done
  base64 -d <<<"$payload" 2>/dev/null | jq -r '[.access[]?.actions[]?] | sort | join(",")'
}

@test "control: Harbor is up and healthy, and knows no project made-by-provider yet" {
  # Harbor's deployments being Available is not every part healthy yet
  # (the core reported "unhealthy" in this test's second CI run,
  # 2027-01-02). So it waits, as images/harbor-core's functional test does.
  eventually "$((TIMEOUT * 2))" harbor_healthy || {
    admin_get /api/v2.0/health | jq -c '[.components[]? | {(.name): .status}] | add' >&2 || true
    fail "Harbor's core does not report itself healthy within $((TIMEOUT * 2))s"
  }
  # Without the admin login working, the checks below would mean nothing.
  run http_status /api/v2.0/users/current
  assert_output 200
  run http_status "/api/v2.0/projects/$PROJECT_NAME"
  assert_output 404
}

@test "the provider made the project: Harbor shows it private, with the storage quota and scan setting asked for; the Project is Synced and Ready" {
  wait_crds || fail "the provider's Project, Account and ProviderConfig kinds were not available within $((TIMEOUT * 3))s"
  provider_config functional stack-test-only-admin
  project functional functional "$PROJECT_NAME"
  wait_for "$PROJECT" Synced
  wait_for "$PROJECT" Ready

  out=$(admin_get "/api/v2.0/projects/$PROJECT_NAME") || fail "Harbor does not know the project $PROJECT_NAME"
  run jq -c '{name, public: .metadata.public, auto_scan: .metadata.auto_scan}' <<<"$out"
  assert_output "{\"name\":\"$PROJECT_NAME\",\"public\":\"false\",\"auto_scan\":\"false\"}"
  id=$(jq -r .project_id <<<"$out")
  # The Project names the project Harbor made.
  run kubectl -n "$NS" get "$PROJECT" -o jsonpath='{.status.atProvider.projectId}'
  assert_output "$id"
  quota=$(admin_get "/api/v2.0/quotas?reference=project&reference_id=$id") || fail "Harbor has no quota for project $id"
  run jq -r '.[0].hard.storage' <<<"$quota"
  assert_output 1073741824
}

@test "the provider made the robot account: Harbor shows it on the project with the settings asked for, and its secret is granted push and pull" {
  jq -n --arg ns "$NS" --arg robot "$ROBOT_NAME" '{
    apiVersion: "robot.harbor.m.crossplane.io/v1alpha1", kind: "Account",
    metadata: { name: "functional", namespace: $ns },
    spec: { providerConfigRef: { name: "functional", kind: "ProviderConfig" },
      writeConnectionSecretToRef: { name: "functional-robot" },
      forProvider: { name: $robot, description: "Made by provider-upjet-harbor", level: "project", duration: 30,
        permissions: [ { kind: "project", namespaceRef: { name: "functional" },
          access: [ { action: "pull", resource: "repository" }, { action: "push", resource: "repository" } ] } ] } } }' |
    kubectl apply -f - >/dev/null
  wait_for "$ROBOT" Synced
  wait_for "$ROBOT" Ready

  rid=$(kubectl -n "$NS" get "$ROBOT" -o jsonpath='{.status.atProvider.robotId}')
  [ -n "$rid" ] || fail "the Account names no robot account"
  out=$(admin_get "/api/v2.0/robots/$rid") || fail "Harbor does not know the robot account $rid"
  run jq -c '{name, level, description, duration, disable,
    permissions: [.permissions[] | {kind, namespace, access: ([.access[] | .action + ":" + .resource] | sort)}]}' <<<"$out"
  assert_output "{\"name\":\"robot\$$PROJECT_NAME+$ROBOT_NAME\",\"level\":\"project\",\"description\":\"Made by provider-upjet-harbor\",\"duration\":30,\"disable\":false,\"permissions\":[{\"kind\":\"project\",\"namespace\":\"$PROJECT_NAME\",\"access\":[\"pull:repository\",\"push:repository\"]}]}"

  # The secret the provider was given by Harbor, in the connection Secret,
  # is the robot account's: the token service grants it push and pull.
  secret=$(kubectl -n "$NS" get secret functional-robot -o json |
    jq -r '.data | to_entries | map(select(.key | test("secret$"))) | .[0].value // empty' | base64 -d)
  [ -n "$secret" ] || fail "the Account's connection Secret holds no robot secret"
  out=$(token "robot\$$PROJECT_NAME+$ROBOT_NAME:$secret")
  run status_of "$out"
  assert_output 200
  run granted "$out"
  assert_output "pull,push"
  # Control: a wrong secret for the same robot is granted nothing. Harbor's
  # token service answers a failed login as an anonymous one, 200 with a
  # token (seen in this test's first CI run, 2027-01-02), and an anonymous
  # caller may do nothing on a private project.
  out=$(token "robot\$$PROJECT_NAME+$ROBOT_NAME:not-the-secret")
  run status_of "$out"
  assert_output 200
  run granted "$out"
  assert_success
  assert_output ""
}

@test "deleting the Account and the Project deleted the robot account and the project in Harbor" {
  rid=$(kubectl -n "$NS" get "$ROBOT" -o jsonpath='{.status.atProvider.robotId}')
  [ -n "$rid" ] || fail "the Account names no robot account"
  kubectl -n "$NS" delete "$ROBOT" --timeout="$((TIMEOUT * 2))s" >/dev/null ||
    fail "the Account was not deleted within $((TIMEOUT * 2))s"
  eventually "$TIMEOUT" robot_gone "$rid" || fail "Harbor still knows robot account $rid ${TIMEOUT}s after its Account was deleted"
  kubectl -n "$NS" delete "$PROJECT" --timeout="$((TIMEOUT * 2))s" >/dev/null ||
    fail "the Project was not deleted within $((TIMEOUT * 2))s"
  eventually "$TIMEOUT" project_gone "$PROJECT_NAME" ||
    fail "Harbor still knows the project $PROJECT_NAME ${TIMEOUT}s after its Project was deleted"
}

@test "control: a Project under a ProviderConfig with a wrong password is never made, and never Ready" {
  wait_crds || fail "the provider's Project, Account and ProviderConfig kinds were not available within $((TIMEOUT * 3))s"
  provider_config "$DENIED_CONFIG" not-the-password
  project functional-denied "$DENIED_CONFIG" never-made

  # The provider asked and Harbor refused it: Synced=False, with Harbor's
  # refusal in the message. A provider that did nothing would show neither.
  kubectl -n "$NS" wait "$DENIED" --for=condition=Synced=False --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    conditions "$DENIED"
    fail "the Project with a wrong password did not report Synced=False within $((TIMEOUT * 2))s"
  }
  run kubectl -n "$NS" get "$DENIED" -o jsonpath='{.status.conditions[?(@.type=="Synced")].message}'
  [[ "$output" =~ 401|[Uu]nauthori[sz]ed|UNAUTHORIZED ]] || fail "the Project's Synced condition does not say Harbor refused the login: $output"
  run kubectl -n "$NS" get "$DENIED" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
  refute_output True
  run http_status /api/v2.0/projects/never-made
  assert_output 404

  # Clean up without ever making it: delete the Project first, then give its
  # ProviderConfig the right password, so the provider can see the project
  # does not exist and let the Project go.
  kubectl -n "$NS" delete "$DENIED" --wait=false >/dev/null
  provider_config "$DENIED_CONFIG" stack-test-only-admin
  kubectl -n "$NS" wait "$DENIED" --for=delete --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    conditions "$DENIED"
    fail "the Project with a wrong password was not deleted within $((TIMEOUT * 2))s"
  }
  run http_status /api/v2.0/projects/never-made
  assert_output 404
}
