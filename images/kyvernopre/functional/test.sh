#!/usr/bin/env bash
# Functional test for kyvernopre, the init container of Kyverno's admission
# controller (ADR-010). Run by scripts/smoke-test.sh once
# images/kyverno/smoke/deploy.sh has Kyverno up with this image as that init
# container; stacks/kyverno runs it against our five images.
#
# At v1.20 kyvernopre checks, before the admission controller starts, for
# what older Kyverno releases left on the cluster, and says so: an orphaned
# webhook configuration (one no current Kyverno manages) gets a Warning
# Event, reason OrphanedWebhookConfigPresent, on the admission controller's
# Deployment, naming it. The test:
#   - makes such a configuration, kyverno-validating-webhook-cfg-debug, with
#     no webhooks in it (it matches nothing), and restarts the admission
#     controller's pod: kyvernopre runs, exits 0, and its Event names the
#     configuration;
#   - control: deletes the configuration and restarts the pod again: kyvernopre
#     exits 0, and no new Event of that reason appears.
# With the image replaced by one that does nothing, there is no Event (or no
# pod at all) and the test fails.
#
# The configuration is cluster-scoped: the test deletes it at the end, and
# smoke/cleanup.sh too. Re-runnable in the same namespace: only Events newer
# than this run's restarts count.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
ORPHAN=kyverno-validating-webhook-cfg-debug
SELECTOR=app.kubernetes.io/component=admission-controller

fail() {
  echo "FAIL - $*" >&2
  exit 1
}
cleanup() {
  kubectl delete validatingwebhookconfiguration "$ORPHAN" --ignore-not-found >/dev/null 2>&1 || true
}
trap cleanup EXIT

# restart: delete the admission controller's pod and wait for the new one's
# kyvernopre to have finished; prints the new pod's creation time (the
# cluster's clock, RFC 3339).
restart() {
  local old pod code deadline
  old=$(kubectl -n "$NS" get pods -l "$SELECTOR" -o jsonpath='{.items[*].metadata.name}')
  [ -n "$old" ] || fail "no admission controller pod in $NS"
  # shellcheck disable=SC2086 # one or more pod names
  kubectl -n "$NS" delete pod $old --wait=false >/dev/null
  deadline=$(($(date +%s) + TIMEOUT * 2))
  while :; do
    pod=$(kubectl -n "$NS" get pods -l "$SELECTOR" -o json | jq -r --arg old " $old " '
      [.items[] | select(.metadata.deletionTimestamp == null) | select(.metadata.name as $n | $old | contains(" " + $n + " ") | not)] | .[0].metadata.name // empty')
    if [ -n "$pod" ]; then
      code=$(kubectl -n "$NS" get pod "$pod" -o json | jq -r '.status.initContainerStatuses[]? | select(.name == "kyverno-pre") | .state.terminated.exitCode // empty')
      [ -z "$code" ] || break
    fi
    [ "$(date +%s)" -lt "$deadline" ] || fail "kyvernopre did not finish in the restarted admission controller pod after $((TIMEOUT * 2))s"
    sleep 3
  done
  [ "$code" = 0 ] || fail "kyvernopre exited $code in pod $pod"
  kubectl -n "$NS" get pod "$pod" -o jsonpath='{.metadata.creationTimestamp}'
}
# events <since>: the notes of OrphanedWebhookConfigPresent Events from
# kyvernopre at or after <since>.
events() {
  kubectl -n "$NS" get events.events.k8s.io -o json | jq -r --arg since "$1" '.items[]
    | select(.reason == "OrphanedWebhookConfigPresent")
    | select((.eventTime // .metadata.creationTimestamp) >= $since)
    | .note'
}

kubectl apply -f - >/dev/null <<YAML
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingWebhookConfiguration
metadata:
  name: $ORPHAN
  labels:
    stakater.com/fn-test: kyvernopre
webhooks: []
YAML
since=$(restart)
echo "ok   - with an orphaned webhook configuration, the restarted admission controller's kyvernopre exited 0"
deadline=$(($(date +%s) + TIMEOUT))
until events "$since" | grep -q "$ORPHAN"; do
  [ "$(date +%s)" -lt "$deadline" ] || fail "kyvernopre left no OrphanedWebhookConfigPresent Event naming $ORPHAN in ${TIMEOUT}s"
  sleep 3
done
echo "ok   - kyvernopre's Warning Event names the orphaned webhook configuration $ORPHAN"

# Control: with the configuration gone, no new Event.
kubectl delete validatingwebhookconfiguration "$ORPHAN" >/dev/null
since=$(restart)
sleep 10
[ -z "$(events "$since")" ] || fail "with no orphaned webhook configuration, kyvernopre still reported one: $(events "$since")"
echo "ok   - control: with no orphaned webhook configuration, kyvernopre exited 0 and reported none"

# Leave the admission controller serving for whatever runs next.
kubectl -n "$NS" rollout status deployment kyverno-admission-controller --timeout="$((TIMEOUT * 2))s" >/dev/null ||
  fail "the admission controller did not become available again"
