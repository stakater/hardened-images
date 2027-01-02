#!/usr/bin/env bats
# Functional test for Reloader v2 (ADR-010). Run by scripts/smoke-test.sh,
# through functional/test.sh and scripts/bats.sh, once Reloader runs in the
# namespace: the smoke pod, scoped to this namespace (image.yaml smoke.args),
# or upstream's chart with watchGlobally false (charts/reloader.values.yaml).
#
# Proves the one thing Reloader exists to do, for both kinds of object:
#   - a Deployment annotated reloader.stakater.com/auto is rolled when a
#     ConfigMap it uses changes;
#   - a Deployment annotated secret.reloader.stakater.com/reload: <name> is
#     rolled when that Secret changes.
# Controls: a change to a ConfigMap no workload uses rolls nothing; and once
# Reloader has acted on the used ConfigMap's change, a Deployment that uses
# the same ConfigMap with no Reloader annotation, and the one that names only
# the Secret, are left alone. A Reloader that restarts nothing is broken; so
# is one that restarts everything.
#
# A roll is a new generation of the Deployment (Reloader changes its pod
# template), and the rollout then completes. Everything is in the test
# namespace and has fixed names; setup_file deletes what an earlier run left
# and makes it anew, with values of its own, so the test can run again in the
# same namespace (T.2). Every kubectl call has a deadline. The workloads are
# UBI minimal (UBI_MINIMAL_IMAGE, tools.env) running sleep.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export SETTLE=${TEST_SETTLE:-15} # how long "nothing happened" is watched for
  RUN=$$-$(date +%s)
  export RUN
  export DEPLOYMENTS="ft-auto ft-named ft-plain"
  delete_objects
  gone() {
    # shellcheck disable=SC2086 # DEPLOYMENTS is a list of names
    [ -z "$(k get deployment $DEPLOYMENTS --ignore-not-found -o name 2>/dev/null)" ] &&
      [ -z "$(k get pod -l stakater.com/reloader-ft=true -o name 2>/dev/null)" ]
  }
  gone || sleep 5
  gone || { echo "the workloads of an earlier run are still there: $(k get deployment,pod 2>&1)" >&2; return 1; }
  make_objects
  local d
  for d in $DEPLOYMENTS; do
    k rollout status "deployment/$d" --timeout="${TIMEOUT}s" >/dev/null || {
      echo "deployment $d did not become ready: $(k describe deployment "$d" 2>&1 | tail -n 15)" >&2
      return 1
    }
  done
  # What each Deployment's generation is before anything changes.
  for d in $DEPLOYMENTS; do
    printf '%s\n' "$(generation "$d")" >"$BATS_FILE_TMPDIR/$d.before"
  done
}

teardown_file() {
  delete_objects
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

k() { kubectl -n "$NS" --request-timeout=30s "$@"; }
generation() { k get deployment "$1" -o jsonpath='{.metadata.generation}'; }
before() { cat "$BATS_FILE_TMPDIR/$1.before"; }
rolled() { [ "$(generation "$1")" != "$(before "$1")" ]; }

delete_objects() {
  # shellcheck disable=SC2086 # DEPLOYMENTS is a list of names
  k delete deployment $DEPLOYMENTS --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
  k delete configmap ft-used ft-unused --ignore-not-found --timeout=30s >/dev/null 2>&1 || true
  k delete secret ft-secret --ignore-not-found --timeout=30s >/dev/null 2>&1 || true
}

# A Deployment of one pod under restricted pod security that reads the given
# ConfigMap and Secret into its environment, with the given annotations.
deployment() { # <name> <annotations as JSON>
  jq -n --arg name "$1" --argjson ann "$2" --arg image "${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}" \
    --arg uid "${TEST_RUN_AS_USER:-}" '{
    apiVersion: "apps/v1", kind: "Deployment",
    metadata: { name: $name, annotations: $ann },
    spec: {
      replicas: 1,
      selector: { matchLabels: { app: $name } },
      template: {
        metadata: { labels: { app: $name, "stakater.com/reloader-ft": "true", "stakater.com/no-internet": "true" } },
        spec: {
          automountServiceAccountToken: false,
          terminationGracePeriodSeconds: 1,
          securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
            + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
          containers: [ {
            name: "workload", image: $image, imagePullPolicy: "IfNotPresent",
            command: [ "sleep", "infinity" ],
            envFrom: [ { configMapRef: { name: "ft-used" }, prefix: "CM_" }, { secretRef: { name: "ft-secret" }, prefix: "S_" } ],
            securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
          } ]
        }
      }
    } }'
}

make_objects() {
  k create configmap ft-used --from-literal=value="used-$RUN" >/dev/null
  k create configmap ft-unused --from-literal=value="unused-$RUN" >/dev/null
  k create secret generic ft-secret --from-literal=value="secret-$RUN" >/dev/null
  {
    deployment ft-auto '{"reloader.stakater.com/auto": "true"}'
    deployment ft-named '{"secret.reloader.stakater.com/reload": "ft-secret"}'
    deployment ft-plain '{}'
  } | k apply -f - >/dev/null
}

@test "control: a change to a ConfigMap no workload uses rolls nothing" {
  k patch configmap ft-unused --type merge -p "{\"data\":{\"value\":\"unused-$RUN-changed\"}}" >/dev/null
  sleep "$SETTLE"
  for d in $DEPLOYMENTS; do
    run rolled "$d"
    assert_failure
  done
}

@test "a Deployment annotated reloader.stakater.com/auto is rolled when a ConfigMap it uses changes" {
  k patch configmap ft-used --type merge -p "{\"data\":{\"value\":\"used-$RUN-changed\"}}" >/dev/null
  run eventually "$TIMEOUT" rolled ft-auto
  assert_success
  run k rollout status deployment/ft-auto --timeout="${TIMEOUT}s"
  assert_success
}

@test "controls: after that roll, the unannotated Deployment and the one naming only the Secret are left alone" {
  # Reloader has acted on the ConfigMap's change (the case above); give it
  # the same time again to act wrongly on the others.
  sleep "$SETTLE"
  run rolled ft-plain
  assert_failure
  run rolled ft-named
  assert_failure
}

@test "a Deployment annotated secret.reloader.stakater.com/reload is rolled when that Secret changes" {
  k patch secret ft-secret --type merge -p "{\"stringData\":{\"value\":\"secret-$RUN-changed\"}}" >/dev/null
  run eventually "$TIMEOUT" rolled ft-named
  assert_success
  run k rollout status deployment/ft-named --timeout="${TIMEOUT}s"
  assert_success
}
