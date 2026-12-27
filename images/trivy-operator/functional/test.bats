#!/usr/bin/env bats
# Functional test for trivy-operator (ADR-010), in bats (story T.2). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# smoke/deploy.sh has the operator up from this image, from upstream's chart,
# watching this namespace, with only the configuration audit on.
#
# Proves the image's job that needs no download, the configuration audit,
# with the checks compiled into it and no route to the internet:
#   - a Deployment whose container may write to its root filesystem (it
#     passes restricted pod security, which does not ask for a read-only one)
#     gets a ConfigAuditReport, on its ReplicaSet, that fails check KSV-0014
#     ("Root file system is not read-only", HIGH) for that container;
# Control: the same Deployment with readOnlyRootFilesystem: true gets a
# report too, and that check is not among its failures.
# Not tested: the vulnerability, SBOM and exposed-secret scans. They run
# scan jobs with a trivy image and need trivy's database, which this test
# cannot download (no route to the internet).
# The image under test replaced by one that does nothing, no report is made,
# and every case fails (the smoke test's mutation check).
#
# Only this namespace. Re-runnable in the same namespace (the smoke test runs
# it twice, then on a do-nothing stand-in): every name carries the run's
# number, so a report from an earlier run never counts, and teardown_file
# removes the Deployments (their ReplicaSets' reports go with them).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export IMAGE=${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}
  RUN=$(date +%s)$RANDOM
  export RUN LOOSE="fn-loose-$RUN" HARDENED="fn-hardened-$RUN"
}

teardown_file() {
  kubectl -n "$NS" delete deployment "$LOOSE" "$HARDENED" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

# workload <name> <readOnlyRootFilesystem: true|false>: a Deployment of one
# pod that sleeps, under restricted pod security, as the test's UID (the
# cluster assigns one where it is empty).
workload() {
  jq -n --arg name "$1" --arg image "$IMAGE" --arg uid "${TEST_RUN_AS_USER:-}" --argjson ro "$2" '{
    apiVersion: "apps/v1", kind: "Deployment", metadata: { name: $name },
    spec: {
      replicas: 1, selector: { matchLabels: { app: $name } },
      template: {
        metadata: { labels: { app: $name } },
        spec: {
          automountServiceAccountToken: false,
          securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
            + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
          containers: [ {
            name: "app", image: $image, command: [ "sleep", "3600" ],
            securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: $ro, capabilities: { drop: ["ALL"] } }
          } ]
        } } } }' | kubectl -n "$NS" apply -f - >/dev/null
}

# report <deployment>: print the ConfigAuditReport of the Deployment's
# ReplicaSet as JSON, once the operator has made it; fail after TIMEOUT * 2.
# The operator audits a ReplicaSet only while it has a running pod.
report() {
  local deadline=$(($(date +%s) + TIMEOUT * 2)) rs="" out=""
  while :; do
    rs=$(kubectl -n "$NS" get replicasets -l "app=$1" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
    if [ -n "$rs" ]; then
      out=$(kubectl -n "$NS" get configauditreports.aquasecurity.github.io -o json 2>/dev/null |
        jq -c --arg rs "$rs" '[.items[] | select(any(.metadata.ownerReferences[]?; .kind == "ReplicaSet" and .name == $rs))] | first // empty' || true)
      [ -z "$out" ] || {
        printf '%s\n' "$out"
        return 0
      }
    fi
    [ "$(date +%s)" -lt "$deadline" ] || {
      echo "no ConfigAuditReport for ${rs:-the ReplicaSet of $1} after $((TIMEOUT * 2))s (is the operator running?)" >&2
      kubectl -n "$NS" get pods -l "app=$1" >&2 || true
      return 1
    }
    sleep 2
  done
}

# The failed checks of a report, one per line: <id> <severity>. Only failed
# checks are recorded (the chart's reportRecordFailedChecksOnly).
failed() {
  jq -r '.report.checks[]? | select(.success == false) | "\(.checkID) \(.severity)"'
}

@test "a Deployment that may write to its root filesystem gets a ConfigAuditReport that fails KSV-0014 (HIGH)" {
  run workload "$LOOSE" false
  assert_success
  run report "$LOOSE"
  assert_success
  json=$output
  run jq -r '.report.scanner.name' <<<"$json"
  assert_output "Trivy"
  run failed <<<"$json"
  assert_success
  assert_line --regexp 'KSV-?0*14 HIGH$'
  run jq -r '[.report.checks[]? | select((.checkID | test("KSV-?0*14$")) and .success == false) | .messages[]?] | join(" ")' <<<"$json"
  assert_output --partial "'app'"
}

@test "control: the same Deployment with a read-only root filesystem gets a report without that failure" {
  run workload "$HARDENED" true
  assert_success
  run report "$HARDENED"
  assert_success
  json=$output
  run failed <<<"$json"
  assert_success
  refute_line --regexp 'KSV-?0*14 '
}
