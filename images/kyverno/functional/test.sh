#!/usr/bin/env bash
# Functional test for the Kyverno admission controller (ADR-010). Run by
# scripts/smoke-test.sh once smoke/deploy.sh has Kyverno up with this image
# as its admission controller; stacks/kyverno runs it against our five images.
#
# Proves the admission controller enforces a policy, with two
# NamespacedValidatingPolicies in the test namespace (policies.kyverno.io/v1;
# Kyverno v1.20 no longer enforces the legacy kyverno.io kinds), each matching
# only the Pods of this run and its mode:
#   - Deny: a Pod without the label "team" is refused, with the policy's
#     message; a Pod with it is admitted;
#   - control, Audit: the same non-compliant Pod is admitted.
# Pods are sent with a server-side dry run: the API server runs every
# admission webhook, Kyverno's included, and stores nothing, so the test
# needs no image to run. The policies' failurePolicy is Ignore, so a Kyverno
# that does not answer leaves the namespace usable: with the image replaced
# by one that does nothing, the non-compliant Pod is admitted, and the test
# fails.
#
# Re-runnable in the same namespace: every name carries the run's number, and
# the policies are deleted at the end.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
# Never pulled: the Pods are only dry runs. Any pinned image does.
IMG=${KUBECTL_IMAGE:?KUBECTL_IMAGE must be set (tools.env)}
RUN=$(date +%s)$RANDOM

fail() {
  echo "FAIL - $*" >&2
  exit 1
}
cleanup() {
  kubectl -n "$NS" delete namespacedvalidatingpolicies.policies.kyverno.io "fn-deny-$RUN" "fn-audit-$RUN" --ignore-not-found >/dev/null 2>&1 || true
}
trap cleanup EXIT

policy() { # <mode: Deny or Audit>
  local name lower
  lower=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  name="fn-$lower-$RUN"
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: policies.kyverno.io/v1
kind: NamespacedValidatingPolicy
metadata:
  name: $name
spec:
  validationActions: [$1]
  failurePolicy: Ignore
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: [v1]
        operations: [CREATE]
        resources: [pods]
  matchConditions:
    - name: this-run
      expression: "has(object.metadata.labels) && object.metadata.labels[?'stakater.com/fn-run'].orValue('') == '$RUN' && object.metadata.labels[?'stakater.com/fn-mode'].orValue('') == '$lower'"
  validations:
    - expression: "'team' in object.metadata.labels"
      message: "fn-$RUN: the label team is required"
YAML
}

pod() { # <name> <mode> [team]: a server-side dry run of a Pod; prints the API server's answer
  local team=""
  [ -z "${3:-}" ] || team="team: $3"
  kubectl -n "$NS" create --dry-run=server -f - 2>&1 <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $1
  labels:
    stakater.com/fn-run: "$RUN"
    stakater.com/fn-mode: $2
    $team
spec:
  restartPolicy: Never
  securityContext:
    runAsNonRoot: true
    seccompProfile: {type: RuntimeDefault}
  containers:
    - name: c
      image: $IMG
      securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true
        capabilities: {drop: [ALL]}
YAML
}

# Kyverno registers a webhook for a policy's resources once it has read the
# policy: until then a Pod is admitted unchecked. Wait for the refusal.
policy Deny
deadline=$(($(date +%s) + TIMEOUT))
while :; do
  if out=$(pod "fn-bad-$RUN" deny); then
    :
  elif grep -q "fn-$RUN: the label team is required" <<<"$out"; then
    break
  fi
  [ "$(date +%s)" -lt "$deadline" ] || fail "a Pod without the label team is not refused with the policy's message after ${TIMEOUT}s under a Deny policy (last answer: $out)"
  sleep 3
done
echo "ok   - Deny: a Pod without the label team is refused, with the policy's message"

out=$(pod "fn-good-$RUN" deny platform) || fail "a Pod with the label team is refused under the Deny policy: $out"
echo "ok   - Deny: a Pod with the label team is admitted"

# Control: in Audit mode the same Pod is admitted. Wait until Kyverno has
# read the policy (its status says so), so admission is not merely early.
policy Audit
deadline=$(($(date +%s) + TIMEOUT))
until [ "$(kubectl -n "$NS" get namespacedvalidatingpolicies.policies.kyverno.io "fn-audit-$RUN" -o jsonpath='{.status.conditionStatus.ready}' 2>/dev/null)" = true ]; do
  [ "$(date +%s)" -lt "$deadline" ] || fail "the Audit policy is not ready after ${TIMEOUT}s"
  sleep 3
done
out=$(pod "fn-bad-$RUN" audit) || fail "a Pod without the label team is refused under an Audit policy: $out"
echo "ok   - control: Audit: a Pod without the label team is admitted"
