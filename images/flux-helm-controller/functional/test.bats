#!/usr/bin/env bats
# Functional test for the Flux helm controller (ADR-010), in bats. Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# smoke/deploy.sh (flux-source-controller's) has Flux up with this image as
# its helm-controller and the chart server (flux-fixture) in the namespace.
# stacks/flux runs it against our four images.
#
# Proves helm-controller's main jobs, from a chart repository in the
# namespace:
#   - a HelmRelease installs a chart: the chart's object exists with the
#     values given, Helm manages it, and the release is deployed at the
#     chart's version;
#   - a change of values upgrades the release (revision 2, the object
#     updated).
# Controls: the release's object does not exist before; a HelmRelease of a
# chart version the repository does not have installs nothing and is not
# Ready, and says why.
#
# Re-runnable in the same namespace: every name carries the run's number, and
# teardown_file deletes the run's objects while the controllers still run
# (deleting a HelmRelease uninstalls it).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN REPO="fn-helm-$RUN"
}

teardown_file() {
  load ../../flux-source-controller/functional/flux
  delete_run helmreleases.helm.toolkit.fluxcd.io
  delete_run helmrepositories.source.toolkit.fluxcd.io
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  load ../../flux-source-controller/functional/flux
}

helmrelease() { # <name> <chart version> <greeting>
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata:
  name: $1
  labels: { stakater.com/fn-run: "$RUN" }
spec:
  interval: 1h
  chart:
    spec:
      chart: fn-chart
      version: "$2"
      sourceRef: { kind: HelmRepository, name: $REPO }
  values:
    greeting: $3
YAML
}

@test "a HelmRepository from the chart server in the namespace is Ready (source-controller)" {
  chart_publish "$REPO" fn-chart 0.1.0
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: source.toolkit.fluxcd.io/v1
kind: HelmRepository
metadata:
  name: $REPO
  labels: { stakater.com/fn-run: "$RUN" }
spec:
  interval: 1h
  url: $FIXTURE_URL/charts/$REPO/
YAML
  run ready "helmrepository.source.toolkit.fluxcd.io/$REPO"
  assert_success
}

@test "control: the release's ConfigMap does not exist before a HelmRelease installs the chart" {
  run kubectl -n "$NS" get configmap "$REPO"
  assert_failure
}

@test "a HelmRelease installs the chart, with its values, at the chart's version" {
  helmrelease "$REPO" 0.1.0 hello
  run ready "helmrelease.helm.toolkit.fluxcd.io/$REPO"
  assert_success
  # Helm names the release after the HelmRelease, and the chart names its
  # ConfigMap after the release.
  run kubectl -n "$NS" get configmap "$REPO" -o jsonpath='{.data.greeting} {.metadata.labels.app\.kubernetes\.io/managed-by}'
  assert_output "hello Helm"
  run kubectl -n "$NS" get "helmrelease.helm.toolkit.fluxcd.io/$REPO" -o jsonpath='{.status.history[0].status} {.status.history[0].chartVersion} {.status.history[0].version}'
  assert_output "deployed 0.1.0 1"
}

@test "a change of values upgrades the release" {
  helmrelease "$REPO" 0.1.0 changed
  run until_jsonpath "helmrelease.helm.toolkit.fluxcd.io/$REPO" '{.status.history[0].version} {.status.history[0].status}' "2 deployed"
  assert_success
  run kubectl -n "$NS" get configmap "$REPO" -o jsonpath='{.data.greeting}'
  assert_output changed
}

@test "control: a HelmRelease of a chart version the repository does not have installs nothing, is not Ready, and the controller says why" {
  helmrelease "fn-missing-$RUN" 9.9.9 hello
  run not_ready "helmrelease.helm.toolkit.fluxcd.io/fn-missing-$RUN"
  assert_success
  refute_output ""
  run kubectl -n "$NS" get configmap "fn-missing-$RUN"
  assert_failure
}
