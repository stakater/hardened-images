#!/usr/bin/env bats
# Functional test for the Flux kustomize controller (ADR-010), in bats. Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# smoke/deploy.sh (flux-source-controller's) has Flux up with this image as
# its kustomize-controller and the Git server (flux-fixture) in the namespace.
# stacks/flux runs it against our four images.
#
# Proves kustomize-controller's main jobs, GitOps from a repository in the
# namespace:
#   - a Kustomization builds a directory of the repository (with a
#     kustomization.yaml) and applies it: the objects exist, carry Flux's
#     labels, and the Kustomization is Ready at the commit;
#   - a change in Git is applied: changed data is updated, and the object of
#     a file removed from Git is pruned.
# Controls: the objects do not exist before the Kustomization; a Kustomization
# of a path the repository does not have is not Ready, and says why.
#
# Re-runnable in the same namespace: every name carries the run's number, and
# teardown_file deletes the run's objects while the controllers still run
# (deleting a Kustomization prunes what it applied).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN REPO="fn-kust-$RUN"
}

teardown_file() {
  load ../../flux-source-controller/functional/flux
  delete_run kustomizations.kustomize.toolkit.fluxcd.io
  delete_run gitrepositories.source.toolkit.fluxcd.io
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  load ../../flux-source-controller/functional/flux
}

kustomization() { # <name> <path>
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: $1
  labels: { stakater.com/fn-run: "$RUN" }
spec:
  interval: 1h
  path: $2
  prune: true
  targetNamespace: $NS
  sourceRef: { kind: GitRepository, name: $REPO }
YAML
}

@test "a GitRepository from the Git server in the namespace is Ready (source-controller)" {
  repo_init "$REPO"
  printf 'resources: [greeting.yaml, extra.yaml]\n' | put "$REPO" app/kustomization.yaml
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: %s\ndata:\n  greeting: hello\n' "$REPO" | put "$REPO" app/greeting.yaml
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: %s-extra\ndata:\n  kept: "no"\n' "$REPO" | put "$REPO" app/extra.yaml
  commit "$REPO" first >/dev/null
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: source.toolkit.fluxcd.io/v1
kind: GitRepository
metadata:
  name: $REPO
  labels: { stakater.com/fn-run: "$RUN" }
spec:
  interval: 1h
  url: $FIXTURE_URL/git/$REPO.git
  ref: { branch: main }
YAML
  run ready "gitrepository.source.toolkit.fluxcd.io/$REPO"
  assert_success
}

@test "control: the ConfigMaps in Git do not exist before a Kustomization applies them" {
  run kubectl -n "$NS" get configmap "$REPO"
  assert_failure
  run kubectl -n "$NS" get configmap "$REPO-extra"
  assert_failure
}

@test "a Kustomization applies the directory from Git, and is Ready at its commit" {
  kustomization "$REPO" ./app
  run ready "kustomization.kustomize.toolkit.fluxcd.io/$REPO"
  assert_success
  revision=$(kubectl -n "$NS" get "gitrepository.source.toolkit.fluxcd.io/$REPO" -o jsonpath='{.status.artifact.revision}')
  run kubectl -n "$NS" get "kustomization.kustomize.toolkit.fluxcd.io/$REPO" -o jsonpath='{.status.lastAppliedRevision}'
  assert_output "$revision"
  run kubectl -n "$NS" get configmap "$REPO" -o jsonpath='{.data.greeting} {.metadata.labels.kustomize\.toolkit\.fluxcd\.io/name}'
  assert_output "hello $REPO"
  run kubectl -n "$NS" get configmap "$REPO-extra"
  assert_success
}

@test "a change in Git is applied: changed data is updated, and a removed file's object is pruned" {
  fixture "rm /srv/work/$REPO/app/extra.yaml"
  printf 'resources: [greeting.yaml]\n' | put "$REPO" app/kustomization.yaml
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: %s\ndata:\n  greeting: changed\n' "$REPO" | put "$REPO" app/greeting.yaml
  sha=$(commit "$REPO" second)
  reconcile "gitrepository.source.toolkit.fluxcd.io/$REPO"
  run until_jsonpath "gitrepository.source.toolkit.fluxcd.io/$REPO" '{.status.artifact.revision}' "main@sha1:$sha"
  assert_success
  reconcile "kustomization.kustomize.toolkit.fluxcd.io/$REPO"
  run until_jsonpath "kustomization.kustomize.toolkit.fluxcd.io/$REPO" '{.status.lastAppliedRevision}' "main@sha1:$sha"
  assert_success
  run kubectl -n "$NS" get configmap "$REPO" -o jsonpath='{.data.greeting}'
  assert_output changed
  run until_gone "configmap/$REPO-extra"
  assert_success
}

@test "control: a Kustomization of a path the repository does not have is not Ready, and the controller says why" {
  kustomization "fn-missing-$RUN" ./no-such-path
  run not_ready "kustomization.kustomize.toolkit.fluxcd.io/fn-missing-$RUN"
  assert_success
  assert_output --partial no-such-path
}
