#!/usr/bin/env bats
# Functional test for Argo CD (ADR-010, story B). Run by scripts/smoke-test.sh,
# through functional/test.sh and scripts/bats.sh, once smoke/deploy.sh has
# upstream's namespaced install up with this image for every Argo CD
# component, our Valkey as its cache, and a git server (pod "git") serving
# apps.git.
#
# Proves Argo CD does what SCO uses it for, deploying from git:
#   - an Application of plain manifests syncs: its object appears in the
#     cluster, and the Application says Synced and Healthy;
#   - a change committed to git is applied;
#   - the tools the repo server runs: a Kustomize directory and a Helm chart
#     are rendered and applied;
#   - the ApplicationSet controller makes an Application from a generator,
#     which syncs;
#   - the cache is Valkey, and holds what Argo CD cached there;
#   - the API server serves the web UI built into the binary, and its version.
# Control: an Application whose path is not in git creates nothing, and says
# why. Every name carries this run's number, so the test passes again in the
# same namespace (scripts/smoke-test.sh runs it twice).
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export WAIT=${TEST_TIMEOUT:-90}
  RUN="r$(date +%s)$RANDOM"
  export RUN
  export REPO="http://git.$NS.svc:8080/cgi-bin/git/apps.git"
  export SERVER="/api/v1/namespaces/$NS/services/https:argocd-server:https/proxy"
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# publish <path> <file> <content>: commit a file to apps.git, on main.
publish() {
  kubectl -n "$NS" exec -i git -- sh -c "mkdir -p '/srv/work/apps/$1' && cat >'/srv/work/apps/$1/$2'" <<<"$3" &&
    kubectl -n "$NS" exec git -- sh -c "cd /srv/work/apps && git add -A && git commit -q -m '$RUN: $1/$2' && git push -q origin HEAD:main"
}
head_commit() { kubectl -n "$NS" exec git -- git -C /srv/git/apps.git rev-parse main; }
configmap() { # <name> <content>: a ConfigMap manifest with one key, greeting
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: %s\ndata:\n  greeting: %s\n' "$1" "$2"
}
# application <name> <path>: an Application of apps.git at <path>, synced
# automatically into this namespace.
application() {
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: $1
spec:
  project: default
  source:
    repoURL: $REPO
    targetRevision: main
    path: $2
  destination:
    server: https://kubernetes.default.svc
    namespace: $NS
  syncPolicy:
    automated:
      prune: true
YAML
}
greeting() { kubectl -n "$NS" get configmap "$1" -o jsonpath='{.data.greeting}' 2>/dev/null; }
greeting_is() { [ "$(greeting "$1")" = "$2" ]; }
app_field() { kubectl -n "$NS" get application "$1" -o jsonpath="$2" 2>/dev/null; }
synced_and_healthy() { [ "$(app_field "$1" '{.status.sync.status}/{.status.health.status}')" = "Synced/Healthy" ]; }
comparison_error() { app_field "$1" '{.status.conditions[?(@.type=="ComparisonError")].message}' | grep -q .; }

@test "control: an Application whose path is not in git creates nothing, and says why" {
  run application "$RUN-missing" "$RUN/missing"
  assert_success
  eventually "$WAIT" comparison_error "$RUN-missing" ||
    fail "Argo CD reported no ComparisonError for a path that is not in git within ${WAIT}s: the repo server never looked"
  run app_field "$RUN-missing" '{.status.conditions[?(@.type=="ComparisonError")].message}'
  assert_output --partial "$RUN/missing"
  run kubectl -n "$NS" get configmap "$RUN-missing"
  assert_failure
  run app_field "$RUN-missing" '{.status.sync.status}'
  refute_output Synced
}

@test "an Application of plain manifests syncs from git: its ConfigMap appears, Synced and Healthy" {
  run publish "$RUN/plain" configmap.yaml "$(configmap "$RUN-plain" hello)"
  assert_success
  run application "$RUN-plain" "$RUN/plain"
  assert_success
  eventually "$WAIT" greeting_is "$RUN-plain" hello ||
    fail "ConfigMap $RUN-plain did not appear with greeting=hello within ${WAIT}s (now: '$(greeting "$RUN-plain")')"
  eventually "$WAIT" synced_and_healthy "$RUN-plain" ||
    fail "Application $RUN-plain is not Synced/Healthy: $(app_field "$RUN-plain" '{.status.sync.status}/{.status.health.status}')"
  # Argo CD marks what it applies with the Application that owns it
  # (annotation tracking, Argo CD 3's default).
  run kubectl -n "$NS" get configmap "$RUN-plain" -o jsonpath='{.metadata.annotations.argocd\.argoproj\.io/tracking-id}'
  assert_output --regexp "^$RUN-plain:"
}

@test "a change committed to git is applied, at the new commit" {
  run publish "$RUN/plain" configmap.yaml "$(configmap "$RUN-plain" changed)"
  assert_success
  commit=$(head_commit)
  run kubectl -n "$NS" annotate application "$RUN-plain" argocd.argoproj.io/refresh=hard --overwrite
  assert_success
  eventually "$WAIT" greeting_is "$RUN-plain" changed ||
    fail "the change in git was not applied within ${WAIT}s (greeting is '$(greeting "$RUN-plain")')"
  run app_field "$RUN-plain" '{.status.sync.revision}'
  assert_output "$commit"
}

@test "the repo server renders a Kustomize directory with kustomize" {
  run publish "$RUN/kustomize" configmap.yaml "$(configmap kustomized from-kustomize)"
  assert_success
  run publish "$RUN/kustomize" kustomization.yaml "$(printf 'resources:\n- configmap.yaml\nnamePrefix: %s-\n' "$RUN")"
  assert_success
  run application "$RUN-kustomize" "$RUN/kustomize"
  assert_success
  # namePrefix is Kustomize's doing: the plain manifest says "kustomized".
  eventually "$WAIT" greeting_is "$RUN-kustomized" from-kustomize ||
    fail "ConfigMap $RUN-kustomized did not appear within ${WAIT}s: $(app_field "$RUN-kustomize" '{.status.conditions[*].message}')"
  run app_field "$RUN-kustomize" '{.status.sourceType}'
  assert_output Kustomize
}

@test "the repo server renders a Helm chart with helm" {
  run publish "$RUN/helm" Chart.yaml "$(printf 'apiVersion: v2\nname: functional\nversion: 0.1.0\n')"
  assert_success
  run publish "$RUN/helm" values.yaml "greeting: from-helm"
  assert_success
  # shellcheck disable=SC2016 # a Helm template, not shell
  run publish "$RUN/helm/templates" configmap.yaml "$(configmap '{{ .Release.Name }}' '{{ .Values.greeting }}')"
  assert_success
  run application "$RUN-helm" "$RUN/helm"
  assert_success
  eventually "$WAIT" greeting_is "$RUN-helm" from-helm ||
    fail "ConfigMap $RUN-helm did not appear within ${WAIT}s: $(app_field "$RUN-helm" '{.status.conditions[*].message}')"
  run app_field "$RUN-helm" '{.status.sourceType}'
  assert_output Helm
}

@test "the ApplicationSet controller makes an Application from a generator, which syncs" {
  run publish "$RUN/set" configmap.yaml "$(configmap "$RUN-set" from-set)"
  assert_success
  run kubectl -n "$NS" apply -f - <<YAML
apiVersion: argoproj.io/v1alpha1
kind: ApplicationSet
metadata:
  name: $RUN
spec:
  generators:
  - list:
      elements:
      - name: $RUN-set
  template:
    metadata:
      name: '{{name}}'
    spec:
      project: default
      source:
        repoURL: $REPO
        targetRevision: main
        path: $RUN/set
      destination:
        server: https://kubernetes.default.svc
        namespace: $NS
      syncPolicy:
        automated:
          prune: true
YAML
  assert_success
  eventually "$WAIT" greeting_is "$RUN-set" from-set ||
    fail "the ApplicationSet's Application did not sync within ${WAIT}s: $(kubectl -n "$NS" get applicationset "$RUN" -o jsonpath='{.status.conditions[*].message}' 2>&1)"
  run kubectl -n "$NS" get application "$RUN-set" -o jsonpath='{.metadata.ownerReferences[0].kind}'
  assert_output ApplicationSet
}

@test "the cache is Valkey, and holds Argo CD's manifests and this run's application state" {
  pod=$(kubectl -n "$NS" get pods -l app.kubernetes.io/name=argocd-redis -o jsonpath='{.items[0].metadata.name}')
  pw=$(kubectl -n "$NS" get secret argocd-redis -o jsonpath='{.data.auth}' | base64 -d)
  run kubectl -n "$NS" exec "$pod" -- valkey-cli -a "$pw" --no-auth-warning INFO server
  assert_success
  assert_output --partial "valkey_version:"
  # The repo server caches what it rendered (mfst|...), the controller each
  # Application's resource tree (app|resources-tree|<name>...).
  run kubectl -n "$NS" exec "$pod" -- valkey-cli -a "$pw" --no-auth-warning --scan --pattern 'mfst|*'
  assert_success
  assert_output --partial "mfst|"
  run kubectl -n "$NS" exec "$pod" -- valkey-cli -a "$pw" --no-auth-warning --scan --pattern "app|resources-tree|$RUN-plain*"
  assert_success
  assert_output --partial "$RUN-plain"
}

@test "the API server serves the web UI built into the binary, and its version" {
  run kubectl get --raw "$SERVER/"
  assert_success
  assert_output --partial "<title>Argo CD</title>"
  # The page loads the UI's bundle by its content hash: the bundle is there.
  bundle=$(grep -o 'main\.[0-9a-f]*\.js' <<<"$output" | head -n 1)
  [ -n "$bundle" ] || fail "the UI page names no main.<hash>.js bundle"
  run kubectl get --raw "$SERVER/$bundle"
  assert_success
  [ "${#output}" -gt 100000 ] || fail "the UI bundle $bundle is only ${#output} bytes"
  run kubectl get --raw "$SERVER/api/version"
  assert_success
  version=$(jq -r .Version <<<"$output")
  [ -n "${TEST_PACKAGE_VERSION:-}" ] || TEST_PACKAGE_VERSION=$version
  [ "$version" = "$TEST_PACKAGE_VERSION" ] || fail "the API server says $version, the image is $TEST_PACKAGE_VERSION"
}
