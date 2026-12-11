#!/usr/bin/env bats
# Functional test for function-extra-resources (ADR-010), in bats (story T.2).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once scripts/xpkg-smoke.sh has Crossplane install the package.
#
# The function's job: fetch objects that already exist in the cluster and hand
# them to the functions after it in the pipeline. It makes nothing itself, so
# it is tested next to a function that does: our own function-kcl
# (FUNCTION_KCL_IMAGE in tools.env), which writes what it was handed into a
# ConfigMap.
#
#   - A ConfigMap in the test's namespace, the "source", holds a value made up
#     for this run and a label made up for this run.
#   - "found": function-extra-resources selects ConfigMaps in that namespace
#     by that label, then KCL copies the value of the first one it finds in
#     the pipeline's context into a new ConfigMap. It must hold exactly that
#     value.
#   - "missing" (the control): the same two steps, selecting by a label no
#     object carries. Its ConfigMap must say "none".
# So the value reaches the next step only when the object exists.
#
# It creates cluster-wide objects (a definition, two compositions, a
# ClusterRole, the helper function), named after this test and removed at the
# end; the end waits until they are gone. The source, the compositions and
# the composite resources carry a suffix unique to this run, so the test can
# run again in the same namespace (scripts/smoke-test.sh does) and reads only
# what this run made.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export KCL=${FUNCTION_KCL_IMAGE:?FUNCTION_KCL_IMAGE must be set (tools.env): the function that makes the resources}
  export ROOT="$BATS_TEST_DIRNAME/../../.."
  export HELPER=extraresources-helper-kcl
  VALUE="value-$(date +%s)"
  RUN=$(date +%s)$RANDOM
  export VALUE RUN
  # shellcheck source=scripts/functional-lib.sh
  . "$ROOT/scripts/functional-lib.sh"

  if ! kubectl -n "$NS" get pods -l pkg.crossplane.io/function=function-extra-resources -o name 2>/dev/null | grep -q .; then
    echo "no function-extra-resources pod in namespace $NS" >&2
    return 1
  fi
  # Its "ok" line becomes a note: bats allows only its own case lines in TAP.
  helper=$("$ROOT/scripts/functional-helper-function.sh" install "$HELPER" "$KCL")
  echo "# ${helper#ok   - }" >&3
  apply_definitions
  kubectl wait compositeresourcedefinition.apiextensions.crossplane.io/extraresourcessmokes.smoke.stakater.com \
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
  kubectl -n "$NS" delete extraresourcessmokes.smoke.stakater.com --all --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "extraresources-source-$RUN" "extraresources-found-$RUN" "extraresources-missing-$RUN" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete composition.apiextensions.crossplane.io "extraresources-smoke-found-$RUN" "extraresources-smoke-missing-$RUN" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete compositeresourcedefinition.apiextensions.crossplane.io extraresourcessmokes.smoke.stakater.com --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  kubectl delete clusterrole extraresources-smoke-configmaps --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  "$ROOT/scripts/functional-helper-function.sh" remove "$HELPER" || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$ROOT/scripts/functional-lib.sh"
}

# composition <found|missing> <label value>: fetch the ConfigMaps of the
# test's namespace that carry that label, then write what the context holds
composition() {
  cat <<YAML
apiVersion: apiextensions.crossplane.io/v1
kind: Composition
metadata:
  name: extraresources-smoke-$1-$RUN
spec:
  compositeTypeRef:
    apiVersion: smoke.stakater.com/v1alpha1
    kind: ExtraResourcesSmoke
  mode: Pipeline
  pipeline:
    - step: fetch
      functionRef:
        name: function-extra-resources
      input:
        apiVersion: extra-resources.fn.crossplane.io/v1beta1
        kind: Input
        spec:
          extraResources:
            - apiVersion: v1
              kind: ConfigMap
              namespace: $NS
              into: sources
              type: Selector
              selector:
                minMatch: 0
                matchLabels:
                  - key: smoke.stakater.com/extraresources
                    type: Value
                    value: "$2"
    - step: write
      functionRef:
        name: $HELPER
      input:
        apiVersion: krm.kcl.dev/v1alpha1
        kind: KCLInput
        spec:
          source: |
            oxr = option("params").oxr
            ctx = option("params").ctx or {}
            extra = ctx["apiextensions.crossplane.io/extra-resources"] or {}
            sources = extra.sources or []
            items = [{
                apiVersion: "v1"
                kind: "ConfigMap"
                metadata: {
                    name: "extraresources-" + oxr.metadata.name
                    annotations: {
                        "krm.kcl.dev/composition-resource-name": "configmap"
                    }
                }
                data: {fromSource: sources[0].data.greeting if len(sources) > 0 else "none"}
            }]
YAML
}

apply_definitions() {
  kubectl apply -f - >/dev/null <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: extraresources-smoke-configmaps
  labels:
    rbac.crossplane.io/aggregate-to-crossplane: "true"
rules:
  - apiGroups: [""]
    resources: ["configmaps"]
    verbs: ["*"]
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: extraresources-source-$RUN
  namespace: $NS
  labels:
    smoke.stakater.com/extraresources: "run-$RUN"
data:
  greeting: $VALUE
---
apiVersion: apiextensions.crossplane.io/v2
kind: CompositeResourceDefinition
metadata:
  name: extraresourcessmokes.smoke.stakater.com
spec:
  scope: Namespaced
  group: smoke.stakater.com
  names:
    kind: ExtraResourcesSmoke
    plural: extraresourcessmokes
  versions:
    - name: v1alpha1
      served: true
      referenceable: true
      schema:
        openAPIV3Schema:
          type: object
---
$(composition found "run-$RUN")
---
$(composition missing "nothing-$RUN")
YAML
}

apply_composites() {
  kubectl -n "$NS" apply -f - >/dev/null 2>&1 <<YAML
apiVersion: smoke.stakater.com/v1alpha1
kind: ExtraResourcesSmoke
metadata:
  name: found-$RUN
spec:
  crossplane:
    compositionRef:
      name: extraresources-smoke-found-$RUN
---
apiVersion: smoke.stakater.com/v1alpha1
kind: ExtraResourcesSmoke
metadata:
  name: missing-$RUN
spec:
  crossplane:
    compositionRef:
      name: extraresources-smoke-missing-$RUN
YAML
}

# value <name>: what the ConfigMap of that composite resource holds, once it exists
value() { kubectl -n "$NS" get configmap "extraresources-$1" -o jsonpath='{.data.fromSource}' 2>/dev/null || true; }
has_value() { [ -n "$(value "$1")" ]; }
wait_value() { # <name>: fail, saying why, unless the ConfigMap is made in time
  eventually $((TIMEOUT * 2)) has_value "$1" && return 0
  kubectl -n "$NS" get extraresourcessmokes.smoke.stakater.com "$1" -o json |
    jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
  kubectl -n "$NS" logs -l pkg.crossplane.io/function=function-extra-resources --tail=15 >&2 || true
  fail "the composition '$1' did not make its ConfigMap within $((TIMEOUT * 2))s"
}

@test "control: when no object matches, the next step is handed nothing" {
  wait_value "missing-$RUN"
  run value "missing-$RUN"
  assert_output none
}

@test "the function fetched the existing ConfigMap and handed its data on to the next step" {
  wait_value "found-$RUN"
  run value "found-$RUN"
  assert_output "$VALUE"
  echo "# the next step saw '$output'" >&3
}
