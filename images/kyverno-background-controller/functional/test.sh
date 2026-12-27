#!/usr/bin/env bash
# Functional test for the Kyverno background controller (ADR-010). Run by
# scripts/smoke-test.sh once images/kyverno/smoke/deploy.sh has Kyverno up
# with this image as its background controller; stacks/kyverno runs it
# against our five images.
#
# Proves the background controller generates resources: a
# NamespacedGeneratingPolicy (policies.kyverno.io/v1) makes a ConfigMap
# fn-generated-<run> whenever a ConfigMap of this run labelled
# stakater.com/fn-trigger=yes is created.
#   - control: a ConfigMap of this run without the label generates nothing;
#   - a ConfigMap with it: the generated ConfigMap appears, with the data the
#     policy gives it.
# The admission controller only queues the request (an UpdateRequest); the
# background controller makes the resource, so with the image replaced by
# one that does nothing the ConfigMap never appears and the test fails.
#
# Re-runnable in the same namespace: every name carries the run's number, and
# what it makes is deleted at the end.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
RUN=$(date +%s)$RANDOM
POLICY=fn-generate-$RUN
GENERATED=fn-generated-$RUN

fail() {
  echo "FAIL - $*" >&2
  exit 1
}
cleanup() {
  kubectl -n "$NS" delete namespacedgeneratingpolicies.policies.kyverno.io "$POLICY" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "fn-plain-$RUN" "fn-trigger-$RUN" "$GENERATED" --ignore-not-found >/dev/null 2>&1 || true
}
trap cleanup EXIT

kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: policies.kyverno.io/v1
kind: NamespacedGeneratingPolicy
metadata:
  name: $POLICY
spec:
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: [v1]
        operations: [CREATE]
        resources: [configmaps]
  matchConditions:
    - name: this-run
      expression: "has(object.metadata.labels) && object.metadata.labels[?'stakater.com/fn-run'].orValue('') == '$RUN' && object.metadata.labels[?'stakater.com/fn-trigger'].orValue('') == 'yes'"
  variables:
    - name: configmap
      expression: >-
        [
          {
            "kind": dyn("ConfigMap"),
            "apiVersion": dyn("v1"),
            "metadata": dyn({"name": "$GENERATED"}),
            "data": dyn({"made-by": "kyverno", "run": "$RUN"})
          }
        ]
  generate:
    - expression: generator.apply(variables.configmap)
YAML
deadline=$(($(date +%s) + TIMEOUT))
until [ "$(kubectl -n "$NS" get namespacedgeneratingpolicies.policies.kyverno.io "$POLICY" -o jsonpath='{.status.conditionStatus.ready}' 2>/dev/null)" = true ]; do
  [ "$(date +%s)" -lt "$deadline" ] || fail "the generating policy is not ready after ${TIMEOUT}s"
  sleep 3
done

configmap() { # <name> [trigger]
  local trigger=""
  [ -z "${2:-}" ] || trigger="stakater.com/fn-trigger: \"yes\""
  kubectl -n "$NS" create -f - >/dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: $1
  labels:
    stakater.com/fn-run: "$RUN"
    $trigger
data:
  k: v
YAML
}

# Control first: a ConfigMap without the trigger label generates nothing.
configmap "fn-plain-$RUN" || fail "could not create a ConfigMap"
sleep 10
! kubectl -n "$NS" get configmap "$GENERATED" >/dev/null 2>&1 ||
  fail "a ConfigMap without the trigger label generated $GENERATED"
echo "ok   - control: a ConfigMap without the trigger label generates nothing"

configmap "fn-trigger-$RUN" yes || fail "could not create the trigger ConfigMap"
deadline=$(($(date +%s) + TIMEOUT * 2))
until got=$(kubectl -n "$NS" get configmap "$GENERATED" -o jsonpath='{.data.made-by}/{.data.run}' 2>/dev/null) && [ -n "$got" ]; do
  [ "$(date +%s)" -lt "$deadline" ] || fail "$GENERATED was not generated $((TIMEOUT * 2))s after the trigger ConfigMap was created"
  sleep 3
done
[ "$got" = "kyverno/$RUN" ] || fail "$GENERATED holds '$got', not the policy's data 'kyverno/$RUN'"
echo "ok   - the trigger ConfigMap generates $GENERATED, with the policy's data"
