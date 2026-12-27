#!/usr/bin/env bash
# Functional test for the Kyverno reports controller (ADR-010). Run by
# scripts/smoke-test.sh once images/kyverno/smoke/deploy.sh has Kyverno up
# with this image as its reports controller; stacks/kyverno runs it against
# our five images.
#
# Proves the reports controller records what a policy found: an Audit
# NamespacedValidatingPolicy (policies.kyverno.io/v1) requires the label
# "team" on the ConfigMaps of this run. Two ConfigMaps are created, and
# admitted (Audit refuses nothing):
#   - one without the label: its PolicyReport (wgpolicyk8s.io/v1alpha2, one
#     per resource) records the policy's result as fail, with its message;
#   - control: one with the label: its report records pass, not fail.
# The admission controller only writes ephemeral reports; turning them into
# PolicyReports is the reports controller's job, so with the image replaced
# by one that does nothing no report appears and the test fails.
#
# Re-runnable in the same namespace: every name carries the run's number, and
# what it makes is deleted at the end.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
RUN=$(date +%s)$RANDOM
POLICY=fn-audit-$RUN

fail() {
  echo "FAIL - $*" >&2
  exit 1
}
cleanup() {
  kubectl -n "$NS" delete configmap "fn-bad-$RUN" "fn-good-$RUN" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" delete namespacedvalidatingpolicies.policies.kyverno.io "$POLICY" --ignore-not-found >/dev/null 2>&1 || true
}
trap cleanup EXIT

kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: policies.kyverno.io/v1
kind: NamespacedValidatingPolicy
metadata:
  name: $POLICY
spec:
  validationActions: [Audit]
  failurePolicy: Ignore
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: [v1]
        operations: [CREATE, UPDATE]
        resources: [configmaps]
  matchConditions:
    - name: this-run
      expression: "has(object.metadata.labels) && object.metadata.labels[?'stakater.com/fn-run'].orValue('') == '$RUN'"
  validations:
    - expression: "'team' in object.metadata.labels"
      message: "fn-$RUN: the label team is required"
YAML
deadline=$(($(date +%s) + TIMEOUT))
until [ "$(kubectl -n "$NS" get namespacedvalidatingpolicies.policies.kyverno.io "$POLICY" -o jsonpath='{.status.conditionStatus.ready}' 2>/dev/null)" = true ]; do
  [ "$(date +%s)" -lt "$deadline" ] || fail "the Audit policy is not ready after ${TIMEOUT}s"
  sleep 3
done

configmap() { # <name> [team]
  local team=""
  [ -z "${2:-}" ] || team="team: $2"
  kubectl -n "$NS" create -f - >/dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: $1
  labels:
    stakater.com/fn-run: "$RUN"
    $team
data:
  k: v
YAML
}
configmap "fn-bad-$RUN" || fail "a ConfigMap without the label team was refused under an Audit policy"
configmap "fn-good-$RUN" platform || fail "a ConfigMap with the label team was refused"
echo "ok   - Audit: both ConfigMaps are admitted"

# result <ConfigMap>: the policy's result in the ConfigMap's PolicyReport, or
# nothing yet. A namespaced policy is named there <namespace>/<name>.
result() {
  kubectl -n "$NS" get policyreports.wgpolicyk8s.io -o json 2>/dev/null |
    jq -r --arg n "$1" --arg p "$NS/$POLICY" '.items[] | select(.scope.kind == "ConfigMap" and .scope.name == $n)
      | .results[]? | select(.policy == $p) | .result + " " + (.message // "")' | head -1
}
wait_result() { # <ConfigMap> <result>
  local got="" deadline=$(($(date +%s) + TIMEOUT * 2))
  until got=$(result "$1") && [ "${got%% *}" = "$2" ]; do
    [ "$(date +%s)" -lt "$deadline" ] || fail "the PolicyReport of ConfigMap $1 does not record '$2' for $POLICY after $((TIMEOUT * 2))s (got: '${got:-no report}')"
    sleep 3
  done
  printf '%s' "$got"
}
got=$(wait_result "fn-bad-$RUN" fail)
case "$got" in *"the label team is required"*) ;; *) fail "the report records fail without the policy's message: '$got'" ;; esac
echo "ok   - the PolicyReport of the ConfigMap without the label records fail, with the policy's message"
wait_result "fn-good-$RUN" pass >/dev/null
echo "ok   - control: the PolicyReport of the ConfigMap with the label records pass"
