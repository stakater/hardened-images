#!/usr/bin/env bats
# Functional test for function-go-templating (ADR-010), in bats (story T.2).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once scripts/xpkg-smoke.sh has Crossplane install the package.
#
# The function's job: render the resources of a composition from a Go
# template. It is the only step of the pipeline, so what is made is its doing.
#
# One composition, whose template writes the composite resource's spec.word,
# in capitals, into a ConfigMap, unless the word is "skip". Three composite
# resources:
#   - "one" and "two", with different words made up for this run. Each
#     ConfigMap must hold its own resource's word, in capitals.
#   - "skip" (the control): the template renders nothing for it. Once
#     Crossplane has run the pipeline for it, there must be no ConfigMap.
#
# It creates cluster-wide objects (a definition, a composition, a
# ClusterRole), named after this test and removed at the end; the end waits
# until they are gone. The composition and the composite resources carry a
# suffix unique to this run, so the test can run again in the same namespace
# (scripts/smoke-test.sh does) and reads only what this run made.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export ROOT="$BATS_TEST_DIRNAME/../../.."
  RUN=$(date +%s)$RANDOM
  export RUN
  # shellcheck source=scripts/functional-lib.sh
  . "$ROOT/scripts/functional-lib.sh"

  if ! kubectl -n "$NS" get pods -l pkg.crossplane.io/function=function-go-templating -o name 2>/dev/null | grep -q .; then
    echo "no function-go-templating pod in namespace $NS" >&2
    return 1
  fi
  apply_definitions
  kubectl wait compositeresourcedefinition.apiextensions.crossplane.io/gotemplatingsmokes.smoke.stakater.com \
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
  kubectl -n "$NS" delete gotemplatingsmokes.smoke.stakater.com --all --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "gotemplating-one-$RUN" "gotemplating-two-$RUN" "gotemplating-skip-$RUN" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete composition.apiextensions.crossplane.io "gotemplating-smoke-$RUN" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete compositeresourcedefinition.apiextensions.crossplane.io gotemplatingsmokes.smoke.stakater.com --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete clusterrole gotemplating-smoke-configmaps --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$ROOT/scripts/functional-lib.sh"
}

apply_definitions() {
  kubectl apply -f - >/dev/null <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: gotemplating-smoke-configmaps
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
  name: gotemplatingsmokes.smoke.stakater.com
spec:
  scope: Namespaced
  group: smoke.stakater.com
  names:
    kind: GoTemplatingSmoke
    plural: gotemplatingsmokes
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
apiVersion: apiextensions.crossplane.io/v1
kind: Composition
metadata:
  name: gotemplating-smoke-$RUN
spec:
  compositeTypeRef:
    apiVersion: smoke.stakater.com/v1alpha1
    kind: GoTemplatingSmoke
  mode: Pipeline
  pipeline:
    - step: render
      functionRef:
        name: function-go-templating
      input:
        apiVersion: gotemplating.fn.crossplane.io/v1beta1
        kind: GoTemplate
        source: Inline
        inline:
          template: |
            {{ if ne .observed.composite.resource.spec.word "skip" }}
            ---
            apiVersion: v1
            kind: ConfigMap
            metadata:
              name: gotemplating-{{ .observed.composite.resource.metadata.name }}
              annotations:
                gotemplating.fn.crossplane.io/composition-resource-name: configmap
            data:
              rendered: {{ .observed.composite.resource.spec.word | upper | quote }}
            {{ end }}
YAML
}

apply_composites() {
  kubectl -n "$NS" apply -f - >/dev/null 2>&1 <<YAML
apiVersion: smoke.stakater.com/v1alpha1
kind: GoTemplatingSmoke
metadata:
  name: one-$RUN
spec:
  word: alpha-$RUN
  crossplane:
    compositionRef:
      name: gotemplating-smoke-$RUN
---
apiVersion: smoke.stakater.com/v1alpha1
kind: GoTemplatingSmoke
metadata:
  name: two-$RUN
spec:
  word: beta-$RUN
  crossplane:
    compositionRef:
      name: gotemplating-smoke-$RUN
---
apiVersion: smoke.stakater.com/v1alpha1
kind: GoTemplatingSmoke
metadata:
  name: skip-$RUN
spec:
  word: skip
  crossplane:
    compositionRef:
      name: gotemplating-smoke-$RUN
YAML
}

describe() { # <name>: why a composite resource is in the state it is in
  kubectl -n "$NS" get gotemplatingsmokes.smoke.stakater.com "$1" -o json |
    jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
}
# value <name>: what the ConfigMap of that composite resource holds, once it exists
value() { kubectl -n "$NS" get configmap "gotemplating-$1" -o jsonpath='{.data.rendered}' 2>/dev/null || true; }
has_value() { [ -n "$(value "$1")" ]; }
wait_value() { # <name>: fail, saying why, unless the ConfigMap is made in time
  eventually $((TIMEOUT * 2)) has_value "$1" && return 0
  describe "$1"
  kubectl -n "$NS" logs -l pkg.crossplane.io/function=function-go-templating --tail=15 >&2 || true
  fail "the composition did not make the ConfigMap of '$1' within $((TIMEOUT * 2))s"
}

@test "the template rendered a ConfigMap from the composite resource's field" {
  wait_value "one-$RUN"
  run value "one-$RUN"
  assert_output "ALPHA-$RUN"
  echo "# spec.word alpha-$RUN was rendered as '$output'" >&3
}

@test "a second composite resource, with another word, got its own" {
  wait_value "two-$RUN"
  run value "two-$RUN"
  assert_output "BETA-$RUN"
}

# By now the function has rendered twice. Synced says Crossplane ran the
# pipeline for this one too, so a missing ConfigMap is the template's doing.
@test "control: where the template renders nothing, nothing is made" {
  kubectl -n "$NS" wait "gotemplatingsmokes.smoke.stakater.com/skip-$RUN" --for=condition=Synced --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    describe "skip-$RUN"
    fail "Crossplane did not run the pipeline for 'skip-$RUN' within $((TIMEOUT * 2))s"
  }
  run kubectl -n "$NS" get configmap "gotemplating-skip-$RUN" --ignore-not-found -o name
  assert_success
  assert_output ""
}
