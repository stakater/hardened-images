#!/usr/bin/env bats
# Functional test for Kyverno Policy Reporter (ADR-010). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# smoke/deploy.sh has Policy Reporter up as Deployment and Service
# "policy-reporter", with the wgpolicyk8s.io CRDs and no Kyverno.
#
# Proves Policy Reporter's job: it reads the policy reports a policy engine
# writes and exposes their results. This test writes the reports itself:
#   - a PolicyReport in the namespace with one failing result shows in the
#     REST API (/v1/namespaced-resources/results?status=fail) and in the
#     metric policy_report_result{status="fail"};
#   - a ClusterPolicyReport with one failing result shows in
#     /v1/cluster-resources/results and in cluster_policy_report_result.
# Controls: a PolicyReport with only passing results shows no failure in
# either (but its passing result does show, so it was read); before any
# report is written, this run's policies have no results; and once the
# failing report is deleted, its failure goes from both.
# Every name carries this run's suffix, and each run deletes what it wrote, so
# a second run in the same namespace starts the same way. Requests go through
# the API server's service proxy: kubectl only.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export RUN="r$(date +%s)$$"
  export PROXY="/api/v1/namespaces/$NS/services/policy-reporter:8080/proxy"
  export SOURCE=stakater-functional-test
}

teardown_file() {
  kubectl -n "$NS" delete policyreports.wgpolicyk8s.io -l "stakater.com/functional-run=$RUN" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl delete clusterpolicyreports.wgpolicyk8s.io -l "stakater.com/functional-run=$RUN" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# report <kind> <name> <policy> <result...>: write a v1alpha2 report whose
# results are one per <result> (pass, fail, ...), each about a ConfigMap.
report() {
  local kind=$1 name=$2 policy=$3 meta results
  shift 3
  results=$(printf '%s\n' "$@" | jq -R . | jq -cs --arg policy "$policy" --arg source "$SOURCE" --arg ns "$NS" --arg kind "$kind" '
    to_entries | map({ policy: $policy, rule: ("rule-" + (.key | tostring)), result: .value, source: $source,
      category: "functional test", severity: "high", message: ("result " + .value + " of " + $policy),
      resources: [ ({ apiVersion: "v1", kind: "ConfigMap", name: ("object-" + (.key | tostring)) }
        + (if $kind == "PolicyReport" then { namespace: $ns } else {} end)) ] })')
  meta=$(jq -cn --arg name "$name" --arg run "$RUN" '{ name: $name, labels: { "stakater.com/functional-run": $run } }')
  jq -n --arg kind "$kind" --argjson meta "$meta" --argjson results "$results" '{
    apiVersion: "wgpolicyk8s.io/v1alpha2", kind: $kind, metadata: $meta,
    summary: { pass: ([ $results[] | select(.result == "pass") ] | length),
               fail: ([ $results[] | select(.result == "fail") ] | length),
               warn: 0, error: 0, skip: 0 },
    results: $results }' | if [ "$kind" = PolicyReport ]; then kubectl -n "$NS" apply -f -; else kubectl apply -f -; fi
}

# results <namespaced|cluster> <policy> <status>: how many results the REST
# API holds for the policy with that status.
results() {
  local scope=$1-resources out
  out=$(kubectl get --raw "$PROXY/v1/$scope/results?policies=$2&status=$3&sources=$SOURCE") || return 1
  jq -er '.count' <<<"$out"
}
# metric <name> <policy> <status>: the gauge's value summed over the policy's
# results with that status, or nothing if it has none. The gauge has one
# series per result (its labels include the rule and the resource), so a
# report with two passing results is two series of 1.
metric() {
  local out
  out=$(kubectl get --raw "$PROXY/metrics") || return 1
  awk -v m="$1" -v p="policy=\"$2\"" -v s="status=\"$3\"" 'index($0, m "{") == 1 && index($0, p) && index($0, s) { n++; sum += $NF } END { if (n) print sum }' <<<"$out"
}
is() { [ "$("${@:2}")" = "$1" ]; } # is <want> <command...>

@test "the REST API and the metrics answer" {
  run kubectl get --raw "$PROXY/ready"
  assert_success
  run kubectl get --raw "$PROXY/metrics"
  assert_success
  assert_output --partial "# TYPE"
}

@test "control: before any report is written, this run's policies have no results" {
  run results namespaced "fail-$RUN" fail
  assert_success
  assert_output 0
  run metric policy_report_result "fail-$RUN" fail
  assert_success
  assert_output ""
}

@test "a PolicyReport with one failing result shows in the REST API and the metrics" {
  run report PolicyReport "fail-$RUN" "fail-$RUN" fail
  assert_success
  eventually 60 is 1 results namespaced "fail-$RUN" fail || fail "the REST API shows $(results namespaced "fail-$RUN" fail) failing results for policy fail-$RUN, expected 1"
  eventually 30 is 1 metric policy_report_result "fail-$RUN" fail || fail "policy_report_result{policy=\"fail-$RUN\",status=\"fail\"} is '$(metric policy_report_result "fail-$RUN" fail)', expected 1"
  run kubectl get --raw "$PROXY/v1/namespaced-resources/results?policies=fail-$RUN&status=fail"
  assert_success
  run jq -r '.items[0] | [.namespace, .kind, .name, .rule, .severity] | join(" ")' <<<"$output"
  assert_output "$NS ConfigMap object-0 rule-0 high"
}

@test "control: a PolicyReport with only passing results shows no failure" {
  run report PolicyReport "pass-$RUN" "pass-$RUN" pass pass
  assert_success
  # Read, so the absence of a failure below is not just a report not yet seen.
  eventually 60 is 2 results namespaced "pass-$RUN" pass || fail "the REST API shows $(results namespaced "pass-$RUN" pass) passing results for policy pass-$RUN, expected 2"
  run results namespaced "pass-$RUN" fail
  assert_success
  assert_output 0
  eventually 30 is 2 metric policy_report_result "pass-$RUN" pass || fail "policy_report_result{policy=\"pass-$RUN\",status=\"pass\"} is '$(metric policy_report_result "pass-$RUN" pass)', expected 2"
  run metric policy_report_result "pass-$RUN" fail
  assert_success
  assert_output ""
}

@test "a ClusterPolicyReport with one failing result shows in the REST API and the metrics" {
  run report ClusterPolicyReport "cluster-fail-$RUN" "cluster-fail-$RUN" fail pass
  assert_success
  eventually 60 is 1 results cluster "cluster-fail-$RUN" fail || fail "the REST API shows $(results cluster "cluster-fail-$RUN" fail) failing cluster results for policy cluster-fail-$RUN, expected 1"
  run results cluster "cluster-fail-$RUN" pass
  assert_output 1
  eventually 30 is 1 metric cluster_policy_report_result "cluster-fail-$RUN" fail || fail "cluster_policy_report_result for cluster-fail-$RUN is '$(metric cluster_policy_report_result "cluster-fail-$RUN" fail)', expected 1"
}

@test "control: once the failing report is deleted, its failure goes from the REST API and the metrics" {
  run kubectl -n "$NS" delete policyreports.wgpolicyk8s.io "fail-$RUN" --wait=true --timeout=30s
  assert_success
  eventually 60 is 0 results namespaced "fail-$RUN" fail || fail "the REST API still shows a failing result for the deleted report fail-$RUN"
  eventually 30 is "" metric policy_report_result "fail-$RUN" fail || fail "policy_report_result still has the deleted report's failure"
}
