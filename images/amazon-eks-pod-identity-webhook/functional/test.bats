#!/usr/bin/env bats
# Functional test for the Amazon EKS Pod Identity Webhook (ADR-010), in bats
# (story T.2). Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once smoke/deploy.sh has the webhook up behind the Service
# "pod-identity-webhook" with a serving certificate signed by the test CA in
# ConfigMap webhook-ca.
#
# Proves it does its job, mutating pods so they can assume an AWS IAM role:
#   - a pod whose service account carries eks.amazonaws.com/role-arn gets
#     AWS_ROLE_ARN (that role), AWS_WEB_IDENTITY_TOKEN_FILE and the projected
#     token volume aws-iam-token mounted at that path; the pod starts, and the
#     token the kubelet put there is for audience sts.amazonaws.com;
#   - control: a pod whose service account names no role is admitted through
#     the same webhook and not changed.
#
# The test registers its own MutatingWebhookConfiguration (cluster-scoped):
# failurePolicy Fail, so a webhook that does not answer refuses the pod
# instead of letting it through unchanged; only for pods in this namespace
# (namespaceSelector on kubernetes.io/metadata.name) that carry this run's
# label (objectSelector), so nothing else on the cluster is touched. It is
# labelled with the smoke run, and teardown_file deletes it (smoke/cleanup.sh
# too, if a run is cut short).
#
# Re-runnable in the same namespace: every name carries the run's number, and
# teardown_file removes what the run made. bats runs the cases in this order.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN MWC="pod-identity-webhook-$NS-$RUN" ROLE="arn:aws:iam::111122223333:role/functional-test-$RUN"
  export IRSA_SA="fn-irsa-$RUN" PLAIN_SA="fn-plain-$RUN" POD="fn-irsa-$RUN"
  local ca
  ca=$(kubectl -n "$NS" get configmap webhook-ca -o jsonpath='{.data.ca\.crt}') && [ -n "$ca" ] || {
    echo "no test CA in ConfigMap webhook-ca (smoke/deploy.sh makes it)" >&2
    return 1
  }
  jq -n --arg ns "$NS" --arg role "$ROLE" --arg irsa "$IRSA_SA" --arg plain "$PLAIN_SA" '
    { apiVersion: "v1", kind: "List", items: [
      { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: $irsa, annotations: { "eks.amazonaws.com/role-arn": $role } } },
      { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: $plain } } ] }' |
    kubectl -n "$NS" apply -f - >/dev/null || return 1
  jq -n --arg name "$MWC" --arg ns "$NS" --arg run "$RUN" --arg smoke "${TEST_RUN_ID:-}" \
    --arg ca "$(printf '%s\n' "$ca" | base64 | tr -d '\n')" '
    { apiVersion: "admissionregistration.k8s.io/v1", kind: "MutatingWebhookConfiguration",
      metadata: { name: $name,
        labels: ({ "stakater.com/test-owner": "hardened-images" }
          + (if $smoke == "" then {} else { "stakater.com/smoke-run": $smoke } end)) },
      webhooks: [ {
        name: "pod-identity-webhook.amazonaws.com",
        clientConfig: { service: { name: "pod-identity-webhook", namespace: $ns, path: "/mutate", port: 443 }, caBundle: $ca },
        rules: [ { operations: ["CREATE"], apiGroups: [""], apiVersions: ["v1"], resources: ["pods"] } ],
        namespaceSelector: { matchLabels: { "kubernetes.io/metadata.name": $ns } },
        objectSelector: { matchLabels: { "pod-identity-test": $run } },
        failurePolicy: "Fail", sideEffects: "None", timeoutSeconds: 10,
        admissionReviewVersions: ["v1"] } ] }' | kubectl create -f - >/dev/null
}

teardown_file() {
  kubectl delete mutatingwebhookconfiguration "$MWC" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pod "$POD" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete serviceaccount "$IRSA_SA" "$PLAIN_SA" --ignore-not-found >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# pod <name> <service account> [kubectl create flags...]: a pod under
# restricted pod security, with this run's label; prints the admitted object.
pod() {
  local name=$1 sa=$2
  shift 2
  jq -n --arg name "$name" --arg sa "$sa" --arg run "$RUN" --arg image "${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}" \
    --arg uid "${TEST_RUN_AS_USER:-}" '
    { apiVersion: "v1", kind: "Pod", metadata: { name: $name, labels: { "pod-identity-test": $run } },
      spec: { serviceAccountName: $sa, restartPolicy: "Never", terminationGracePeriodSeconds: 1,
        securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
        containers: [ { name: "app", image: $image, command: ["sleep", "3600"],
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } } ] } }' |
    kubectl -n "$NS" create -o json "$@" -f -
}
# mutated <pod JSON>: the container has the role and token file, and the token volume.
mutated() {
  jq -e --arg role "$ROLE" '
    (.spec.containers[0].env // []) as $env
    | ($env | map(select(.name == "AWS_ROLE_ARN"))[0].value) == $role
    and ($env | map(select(.name == "AWS_WEB_IDENTITY_TOKEN_FILE"))[0].value) == "/var/run/secrets/eks.amazonaws.com/serviceaccount/token"
    and ([.spec.volumes[] | select(.name == "aws-iam-token") | .projected.sources[].serviceAccountToken
          | select(.audience == "sts.amazonaws.com" and .path == "token")] | length) == 1
    and ([.spec.containers[0].volumeMounts[] | select(.name == "aws-iam-token"
          and .mountPath == "/var/run/secrets/eks.amazonaws.com/serviceaccount")] | length) == 1' >/dev/null <<<"$1"
}
# The webhook sees a service account once its informer has it, and the API
# server calls a new webhook configuration a moment after it is made: ask
# (server-side dry run, so nothing is stored) until the pod is mutated.
mutated_dry_run() {
  local out
  out=$(pod "$POD-dry" "$IRSA_SA" --dry-run=server 2>/dev/null) && mutated "$out"
}

@test "a pod whose service account names an IAM role gets AWS_ROLE_ARN, AWS_WEB_IDENTITY_TOKEN_FILE and the projected token" {
  eventually "$TIMEOUT" mutated_dry_run || fail "no pod with service account $IRSA_SA was mutated within ${TIMEOUT}s"
  run pod "$POD" "$IRSA_SA"
  assert_success
  mutated "$output" || fail "the stored pod lacks the role, the token file or the token volume: $output"
  kubectl -n "$NS" wait --for=condition=Ready "pod/$POD" --timeout="${TIMEOUT}s" >/dev/null || fail "the mutated pod did not start"
  run kubectl -n "$NS" exec "$POD" -- sh -c 'echo "$AWS_ROLE_ARN"; cat "$AWS_WEB_IDENTITY_TOKEN_FILE"'
  assert_success
  assert_line --index 0 "$ROLE"
  local claims
  claims=$(sed -n 2p <<<"$output" | cut -d. -f2 | tr '_-' '/+')
  while [ $((${#claims} % 4)) -ne 0 ]; do claims="$claims="; done
  run jq -rn --arg c "$claims" '$c | @base64d | fromjson | .aud | if type == "array" then .[] else . end'
  assert_success
  assert_line "sts.amazonaws.com"
}

@test "control: a pod whose service account names no role is admitted through the webhook unchanged" {
  run pod "$POD-plain" "$PLAIN_SA" --dry-run=server
  assert_success
  run jq -e '([.spec.containers[0].env // [] | .[] | select(.name | startswith("AWS_"))] | length) == 0
    and ([.spec.volumes // [] | .[] | select(.name == "aws-iam-token")] | length) == 0' <<<"$output"
  assert_success
}
