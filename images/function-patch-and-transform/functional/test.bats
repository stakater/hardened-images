#!/usr/bin/env bats
# Functional test for function-patch-and-transform (ADR-010), in bats (story
# T.2). Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once scripts/xpkg-smoke.sh has Crossplane install the
# package.
#
# The function's job: make the resources a composition lists, each from its
# base, and patch them with values of the composite resource, transformed on
# the way. It is the only step of the pipeline, so what is made is its doing.
#
# Two composite resources with the same spec.word, made up for this run, and
# the same base, a ConfigMap whose data.greeting is "base":
#   - "with": a patch copies spec.word into data.greeting through a string
#     format transform. The ConfigMap must hold "hello-<word>".
#   - "without" (the control): no patch. The ConfigMap must still say "base".
# So the value is the patch's doing, and its shape the transform's.
#
# It creates cluster-wide objects (a definition, two compositions, a
# ClusterRole), named after this test and removed at the end; the end waits
# until they are gone. The compositions, the composite resources and the
# ConfigMaps carry a suffix unique to this run, so the test can run again in
# the same namespace (scripts/smoke-test.sh does) and reads only what this run
# made.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export ROOT="$BATS_TEST_DIRNAME/../../.."
  RUN=$(date +%s)$RANDOM
  export RUN
  # shellcheck source=scripts/functional-lib.sh
  . "$ROOT/scripts/functional-lib.sh"

  if ! kubectl -n "$NS" get pods -l pkg.crossplane.io/function=function-patch-and-transform -o name 2>/dev/null | grep -q .; then
    echo "no function-patch-and-transform pod in namespace $NS" >&2
    return 1
  fi
  apply_definitions
  kubectl wait compositeresourcedefinition.apiextensions.crossplane.io/patchtransformsmokes.smoke.stakater.com \
    --for=condition=Established --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
    echo "Crossplane did not establish the test's composite resource definition within ${TIMEOUT}s" >&2
    return 1
  }
  # The new API may take a moment to be served.
  eventually "$TIMEOUT" apply_composites || {
    echo "could not create the test's composite resources within ${TIMEOUT}s" >&2
    return 1
  }
}

teardown_file() {
  kubectl -n "$NS" delete patchtransformsmokes.smoke.stakater.com --all --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "patchtransform-with-$RUN" "patchtransform-without-$RUN" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete composition.apiextensions.crossplane.io "patchtransform-smoke-with-$RUN" "patchtransform-smoke-without-$RUN" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete compositeresourcedefinition.apiextensions.crossplane.io patchtransformsmokes.smoke.stakater.com --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete clusterrole patchtransform-smoke-configmaps --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$ROOT/scripts/functional-lib.sh"
}

# composition <with|without> [<patches>]: one composition, whose only step
# makes a ConfigMap from the base, with the patches given
composition() {
  cat <<YAML
apiVersion: apiextensions.crossplane.io/v1
kind: Composition
metadata:
  name: patchtransform-smoke-$1-$RUN
spec:
  compositeTypeRef:
    apiVersion: smoke.stakater.com/v1alpha1
    kind: PatchTransformSmoke
  mode: Pipeline
  pipeline:
    - step: compose
      functionRef:
        name: function-patch-and-transform
      input:
        apiVersion: pt.fn.crossplane.io/v1beta1
        kind: Resources
        resources:
          - name: configmap
            base:
              apiVersion: v1
              kind: ConfigMap
              metadata:
                name: patchtransform-$1-$RUN
              data:
                greeting: base
${2:-}
YAML
}

patches() {
  cat <<'YAML'
            patches:
              - type: FromCompositeFieldPath
                fromFieldPath: spec.word
                toFieldPath: data.greeting
                transforms:
                  - type: string
                    string:
                      type: Format
                      fmt: "hello-%s"
YAML
}

apply_definitions() {
  kubectl apply -f - >/dev/null <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: patchtransform-smoke-configmaps
  labels:
    rbac.crossplane.io/aggregate-to-crossplane: "true"
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["*"]
---
apiVersion: apiextensions.crossplane.io/v2
kind: CompositeResourceDefinition
metadata:
  name: patchtransformsmokes.smoke.stakater.com
spec:
  scope: Namespaced
  group: smoke.stakater.com
  names:
    kind: PatchTransformSmoke
    plural: patchtransformsmokes
  versions:
    - name: v1alpha1
      served: true
      referenceable: true
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              properties:
                word:
                  type: string
---
$(composition with "$(patches)")
---
$(composition without)
YAML
}

apply_composites() {
  kubectl -n "$NS" apply -f - >/dev/null 2>&1 <<YAML
apiVersion: smoke.stakater.com/v1alpha1
kind: PatchTransformSmoke
metadata:
  name: with-$RUN
spec:
  word: word-$RUN
  crossplane:
    compositionRef:
      name: patchtransform-smoke-with-$RUN
---
apiVersion: smoke.stakater.com/v1alpha1
kind: PatchTransformSmoke
metadata:
  name: without-$RUN
spec:
  word: word-$RUN
  crossplane:
    compositionRef:
      name: patchtransform-smoke-without-$RUN
YAML
}

# value <name>: what the ConfigMap of that composite resource holds, once it exists
value() { kubectl -n "$NS" get configmap "patchtransform-$1" -o jsonpath='{.data.greeting}' 2>/dev/null || true; }
has_value() { [ -n "$(value "$1")" ]; }
wait_value() { # <name>: fail, saying why, unless the ConfigMap is made in time
  eventually $((TIMEOUT * 2)) has_value "$1" && return 0
  kubectl -n "$NS" get patchtransformsmokes.smoke.stakater.com "$1" -o json |
    jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
  kubectl -n "$NS" logs -l pkg.crossplane.io/function=function-patch-and-transform --tail=15 >&2 || true
  fail "the composition '$1' did not make its ConfigMap within $((TIMEOUT * 2))s"
}

@test "control: without a patch, the ConfigMap keeps the base's value" {
  wait_value "without-$RUN"
  run value "without-$RUN"
  assert_output base
}

@test "the patch copied the composite resource's field into the ConfigMap, through the transform" {
  wait_value "with-$RUN"
  run value "with-$RUN"
  assert_output "hello-word-$RUN"
  echo "# spec.word word-$RUN became '$output'" >&3
}
