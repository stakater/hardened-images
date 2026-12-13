#!/usr/bin/env bats
# Functional test for the Flux source controller (ADR-010), in bats. Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# smoke/deploy.sh has Flux up with this image as its source-controller and the
# Git and chart server (flux-fixture) in the namespace. stacks/flux runs it
# against our four images.
#
# Proves source-controller's main jobs, from sources in the namespace only:
#   - a GitRepository is fetched over HTTP, at the commit pushed, with go-git
#     (the image has no git binary);
#   - its artifact is served by source-controller, holds the repository's
#     files, and has the digest the status gives;
#   - a new commit moves the GitRepository to it;
#   - a HelmRepository is indexed, and a HelmChart from it is packaged.
# Controls: a GitRepository of a repository that does not exist, and a
# HelmChart of a version the repository does not have, are reported not
# Ready, with a reason, by the controller.
#
# Re-runnable in the same namespace (the smoke test runs it twice, then on a
# do-nothing stand-in): every name carries the run's number, and
# teardown_file deletes the run's objects while the controllers still run.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN REPO="fn-src-$RUN"
}

teardown_file() {
  load flux
  delete_run helmcharts.source.toolkit.fluxcd.io,helmrepositories.source.toolkit.fluxcd.io,gitrepositories.source.toolkit.fluxcd.io
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  load flux
}

gitrepository() { # <name> <repository>
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: source.toolkit.fluxcd.io/v1
kind: GitRepository
metadata:
  name: $1
  labels: { stakater.com/fn-run: "$RUN" }
spec:
  interval: 1h
  url: $FIXTURE_URL/git/$2.git
  ref: { branch: main }
YAML
}

@test "control: a GitRepository of a repository that does not exist is not Ready, and the controller says why" {
  gitrepository "fn-missing-$RUN" "no-such-$RUN"
  run not_ready "gitrepository.source.toolkit.fluxcd.io/fn-missing-$RUN"
  assert_success
  refute_output ""
}

@test "a GitRepository from the Git server in the namespace is Ready at the commit pushed" {
  repo_init "$REPO"
  printf 'first\n' | put "$REPO" deploy/greeting.txt
  sha=$(commit "$REPO" first)
  [ "${#sha}" = 40 ]
  gitrepository "$REPO" "$REPO"
  run ready "gitrepository.source.toolkit.fluxcd.io/$REPO"
  assert_success
  run kubectl -n "$NS" get "gitrepository.source.toolkit.fluxcd.io/$REPO" -o jsonpath='{.status.artifact.revision}'
  assert_output "main@sha1:$sha"
}

@test "its artifact is served by source-controller, has the digest the status gives, and holds the repository's files" {
  url=$(kubectl -n "$NS" get "gitrepository.source.toolkit.fluxcd.io/$REPO" -o jsonpath='{.status.artifact.url}')
  digest=$(kubectl -n "$NS" get "gitrepository.source.toolkit.fluxcd.io/$REPO" -o jsonpath='{.status.artifact.digest}')
  [ -n "$url" ] && [ -n "$digest" ]
  run fixture "curl -fsS -o /tmp/artifact-$RUN.tgz '$url' && echo sha256:\$(sha256sum /tmp/artifact-$RUN.tgz | cut -d' ' -f1) && tar -xzOf /tmp/artifact-$RUN.tgz deploy/greeting.txt"
  assert_success
  assert_line --index 0 "$digest"
  assert_line --index 1 first
}

@test "a new commit is fetched: the GitRepository moves to it" {
  printf 'second\n' | put "$REPO" deploy/greeting.txt
  sha=$(commit "$REPO" second)
  reconcile "gitrepository.source.toolkit.fluxcd.io/$REPO"
  run until_jsonpath "gitrepository.source.toolkit.fluxcd.io/$REPO" '{.status.artifact.revision}' "main@sha1:$sha"
  assert_success
}

@test "a HelmRepository in the namespace is indexed, and a HelmChart from it is packaged as an artifact" {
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
---
apiVersion: source.toolkit.fluxcd.io/v1
kind: HelmChart
metadata:
  name: $REPO
  labels: { stakater.com/fn-run: "$RUN" }
spec:
  interval: 1h
  chart: fn-chart
  version: 0.1.0
  sourceRef: { kind: HelmRepository, name: $REPO }
YAML
  run ready "helmrepository.source.toolkit.fluxcd.io/$REPO"
  assert_success
  run ready "helmchart.source.toolkit.fluxcd.io/$REPO"
  assert_success
  run kubectl -n "$NS" get "helmchart.source.toolkit.fluxcd.io/$REPO" -o jsonpath='{.status.artifact.revision}'
  assert_output 0.1.0
}

@test "control: a HelmChart of a version the repository does not have is not Ready, and the controller says why" {
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: source.toolkit.fluxcd.io/v1
kind: HelmChart
metadata:
  name: fn-missing-$RUN
  labels: { stakater.com/fn-run: "$RUN" }
spec:
  interval: 1h
  chart: fn-chart
  version: 9.9.9
  sourceRef: { kind: HelmRepository, name: $REPO }
YAML
  run not_ready "helmchart.source.toolkit.fluxcd.io/fn-missing-$RUN"
  assert_success
  assert_output --partial 9.9.9
}
