#!/usr/bin/env bats
# Functional test for the Flux notification controller (ADR-010), in bats. Run
# by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh (flux-source-controller's) has Flux up with this image
# as its notification-controller and the Git and webhook server
# (flux-fixture) in the namespace. stacks/flux runs it against our four
# images.
#
# Proves notification-controller's two jobs:
#   - incoming: a Receiver gets a webhook path; a POST to it asks the
#     GitRepository it names to reconcile now (the request annotation is set);
#   - outgoing: an Alert forwards source-controller's event about a
#     GitRepository it names to a webhook Provider, which gets the event.
# Controls: before the POST the GitRepository has no request; a POST to a
# path no Receiver has is refused (404, from the controller); an Alert that
# names another GitRepository forwards nothing.
#
# Re-runnable in the same namespace: every name carries the run's number, and
# teardown_file deletes the run's objects while the controllers still run.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN REPO="fn-ntf-$RUN"
}

teardown_file() {
  load ../../flux-source-controller/functional/flux
  delete_run receivers.notification.toolkit.fluxcd.io,alerts.notification.toolkit.fluxcd.io,providers.notification.toolkit.fluxcd.io
  delete_run gitrepositories.source.toolkit.fluxcd.io
  kubectl -n "$NS" delete secret "$REPO" --ignore-not-found >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  load ../../flux-source-controller/functional/flux
}

gitrepository() { # <name>
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: source.toolkit.fluxcd.io/v1
kind: GitRepository
metadata:
  name: $1
  labels: { stakater.com/fn-run: "$RUN" }
spec:
  interval: 1h
  url: $FIXTURE_URL/git/$REPO.git
  ref: { branch: main }
YAML
}

alert() { # <name> <webhook> <GitRepository it names>
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: notification.toolkit.fluxcd.io/v1
kind: Provider
metadata:
  name: $1
  labels: { stakater.com/fn-run: "$RUN" }
spec:
  type: generic
  address: $FIXTURE_URL/hook/$2
---
apiVersion: notification.toolkit.fluxcd.io/v1
kind: Alert
metadata:
  name: $1
  labels: { stakater.com/fn-run: "$RUN" }
spec:
  providerRef: { name: $1 }
  eventSeverity: info
  eventSources:
    - { kind: GitRepository, name: $3 }
YAML
}

hooks() { # <webhook>: the requests it got, one JSON document per line
  fixture "for f in /srv/hooks/$1/*.json; do [ -e \"\$f\" ] || continue; tr -d '\n' <\"\$f\"; echo; done"
}

@test "a GitRepository from the Git server in the namespace is Ready (source-controller)" {
  repo_init "$REPO"
  printf 'hello\n' | put "$REPO" greeting.txt
  commit "$REPO" first >/dev/null
  gitrepository "$REPO"
  run ready "gitrepository.source.toolkit.fluxcd.io/$REPO"
  assert_success
}

@test "a Receiver is Ready and gets a webhook path" {
  kubectl -n "$NS" create secret generic "$REPO" --from-literal=token="token-$RUN" >/dev/null
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: notification.toolkit.fluxcd.io/v1
kind: Receiver
metadata:
  name: $REPO
  labels: { stakater.com/fn-run: "$RUN" }
spec:
  type: generic
  secretRef: { name: $REPO }
  resources:
    - { apiVersion: source.toolkit.fluxcd.io/v1, kind: GitRepository, name: $REPO }
YAML
  run ready "receiver.notification.toolkit.fluxcd.io/$REPO"
  assert_success
  run kubectl -n "$NS" get "receiver.notification.toolkit.fluxcd.io/$REPO" -o jsonpath='{.status.webhookPath}'
  assert_output --regexp '^/hook/[0-9a-f]+$'
}

@test "control: before the webhook is called, the GitRepository has no reconcile request" {
  run kubectl -n "$NS" get "gitrepository.source.toolkit.fluxcd.io/$REPO" -o jsonpath='{.metadata.annotations.reconcile\.fluxcd\.io/requestedAt}'
  assert_output ""
}

@test "control: a POST to a path no Receiver has is refused by the controller (404)" {
  run fixture "curl -s -o /dev/null -w '%{http_code}' -X POST http://webhook-receiver.$NS.svc.cluster.local/hook/no-such-$RUN"
  assert_output 404
}

@test "a POST to the Receiver's path asks the GitRepository to reconcile" {
  path=$(kubectl -n "$NS" get "receiver.notification.toolkit.fluxcd.io/$REPO" -o jsonpath='{.status.webhookPath}')
  run fixture "curl -fsS -o /dev/null -X POST http://webhook-receiver.$NS.svc.cluster.local$path"
  assert_success
  deadline=$(($(date +%s) + TIMEOUT))
  until [ -n "$(kubectl -n "$NS" get "gitrepository.source.toolkit.fluxcd.io/$REPO" -o jsonpath='{.metadata.annotations.reconcile\.fluxcd\.io/requestedAt}')" ]; do
    [ "$(date +%s)" -lt "$deadline" ] || fail "the GitRepository has no reconcile request ${TIMEOUT}s after the webhook was called"
    sleep 2
  done
}

@test "an Alert forwards source-controller's event about the GitRepository it names to a webhook Provider" {
  fixture "mkdir -p /srv/hooks/$REPO-a /srv/hooks/$REPO-b"
  alert "$REPO-a" "$REPO-a" "$REPO-alerted"
  alert "$REPO-b" "$REPO-b" "$REPO-other"
  # shortcut: Alerts have no status to wait for; the controller reads them
  # from its cache when an event comes, so give the cache a moment.
  sleep 3
  gitrepository "$REPO-alerted"
  run ready "gitrepository.source.toolkit.fluxcd.io/$REPO-alerted"
  assert_success
  deadline=$(($(date +%s) + TIMEOUT))
  until hooks "$REPO-a" | jq -e --arg name "$REPO-alerted" 'select(.involvedObject.kind == "GitRepository" and .involvedObject.name == $name)' >/dev/null 2>&1; do
    [ "$(date +%s)" -lt "$deadline" ] || fail "the webhook got no event about GitRepository $REPO-alerted within ${TIMEOUT}s; it got: $(hooks "$REPO-a")"
    sleep 2
  done
}

@test "control: an Alert that names another GitRepository forwarded nothing" {
  run hooks "$REPO-b"
  assert_success
  assert_output ""
}
