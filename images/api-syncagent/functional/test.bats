#!/usr/bin/env bats
# Functional test for the kcp API sync agent (ADR-010), in bats (story T.2).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has kcp (our own build) and the agent up in the
# namespace, the agent serving the APIExport "syncagent-smoke" in kcp
# workspace root:provider.
#
# Proves the agent does its job, upstream's core flow (docs/content/
# publish-resources, test/e2e/sync at the pinned tag):
#   - publish: a PublishedResource on the service cluster makes the agent
#     turn the CRD it names into an APIResourceSchema in kcp and add it to the
#     APIExport, so a workspace that binds the export serves the API;
#   - sync down: an object created in that workspace is copied to the service
#     cluster, with its spec;
#   - sync up: status written on the service cluster's copy shows on the
#     object in kcp;
#   - delete: deleting the object in kcp deletes its copy.
# Controls: before the PublishedResource exists, kcp has no schema for the
# resource; and an object the PublishedResource's filter leaves out (no
# stakater.com/sync=yes label) is never copied, while one beside it is.
#
# Everything is named after the run (the CRD and its kind, the
# PublishedResource, the consumer workspace, the objects), so a second run in
# the same namespace, and the mutation check, publish an API that does not
# exist yet. smoke/cleanup.sh removes the CRDs (cluster-scoped) afterwards.
#
# Talks to kcp through "kubectl port-forward", with the admin kubeconfig kcp
# writes into its data directory, and to the service cluster with kubectl.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export EXPORT=syncagent-smoke
  export GROUP=api-syncagent.smoke.stakater.com
  RUN=$(date +%s)$RANDOM
  export RUN
  export KIND="Widget$RUN" PLURAL="widget${RUN}s" WS="run-$RUN"
  WORK=$(mktemp -d)
  export WORK
  kubectl -n "$NS" exec kcp -- cat /data/admin.kubeconfig >"$WORK/admin.kubeconfig" || {
    echo "kcp did not write its admin kubeconfig" >&2
    return 1
  }
  # 3>&-: bats waits for fd 3 to close, so a background process must not hold it.
  kubectl -n "$NS" port-forward pod/kcp :6443 >"$WORK/pf.log" 2>&1 3>&- &
  export PF_PID=$!
  local _
  PORT=""
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    PORT=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$WORK/pf.log" | head -n 1)
    [ -z "$PORT" ] || break
    sleep 1
  done
  [ -n "$PORT" ] || {
    echo "could not forward a port to kcp" >&2
    cat "$WORK/pf.log" >&2
    return 1
  }
  export PORT
}

teardown_file() {
  if [ -n "${PF_PID:-}" ]; then
    kill "$PF_PID" 2>/dev/null || true
    wait "$PF_PID" 2>/dev/null || true
  fi
  rm -rf "${WORK:-}"
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# kcp's serving certificate is issued for its own addresses; "localhost" is
# among them.
kcp() { # kcp <workspace path> <kubectl arguments...>
  local cluster=$1
  shift
  kubectl --kubeconfig "$WORK/admin.kubeconfig" --server "https://127.0.0.1:$PORT/clusters/$cluster" \
    --tls-server-name localhost "$@"
}
# The APIResourceSchemas in the provider workspace for this run's resource.
schemas() {
  kcp root:provider get apiresourceschemas.apis.kcp.io -o json 2>/dev/null |
    jq -r --arg suffix ".$PLURAL.$GROUP" '.items[].metadata.name | select(endswith($suffix))'
}
# The schema the agent says it made for the PublishedResource, once kcp has
# it and the APIExport lists it.
published_schema() {
  local name
  name=$(kubectl get publishedresources.syncagent.kcp.io "publish-$RUN" -o jsonpath='{.status.resourceSchemaName}' 2>/dev/null) || return 1
  [ -n "$name" ] || return 1
  kcp root:provider get apiresourceschemas.apis.kcp.io "$name" >/dev/null 2>&1 || return 1
  kcp root:provider get apiexports.v1alpha1.apis.kcp.io "$EXPORT" -o json 2>/dev/null |
    jq -e --arg name "$name" '.spec.latestResourceSchemas // [] | index($name) != null' >/dev/null || return 1
  echo "$name"
}
served() { kcp "root:$WS" get "$PLURAL.$GROUP" -n default >/dev/null 2>&1; }
local_copy() { # <name> <jsonpath>: of the object's copy on the service cluster
  kubectl -n "$NS" get "$PLURAL.$GROUP" "$1" -o jsonpath="$2" 2>/dev/null
}
synced_down() { [ "$(local_copy "kept-$RUN" '{.spec.message}')" = "hello-$RUN" ]; }
synced_up() { [ "$(kcp "root:$WS" get "$PLURAL.$GROUP" -n default "kept-$RUN" -o jsonpath='{.status.phase}' 2>/dev/null)" = "Ready-$RUN" ]; }
gone() {
  [ -z "$(local_copy "kept-$RUN" "{.metadata.name}")" ] &&
    kcp "root:$WS" get "$PLURAL.$GROUP" -n default "kept-$RUN" 2>&1 | grep -q NotFound
}

@test "control: kcp has no schema for this run's resource before it is published" {
  run schemas
  assert_success
  assert_output ""
}

@test "a PublishedResource makes the agent publish the API: an APIResourceSchema in kcp, listed in the APIExport" {
  kubectl apply -f - >/dev/null <<YAML
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: $PLURAL.$GROUP
spec:
  group: $GROUP
  scope: Namespaced
  names:
    plural: $PLURAL
    singular: widget$RUN
    kind: $KIND
    listKind: ${KIND}List
  versions:
    - name: v1
      served: true
      storage: true
      subresources:
        status: {}
      schema:
        openAPIV3Schema:
          type: object
          properties:
            spec:
              type: object
              properties:
                message:
                  type: string
            status:
              type: object
              properties:
                phase:
                  type: string
YAML
  established() { [ "$(kubectl get crd "$PLURAL.$GROUP" -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null)" = True ]; }
  eventually 60 established || fail "the CRD $PLURAL.$GROUP was not established"
  kubectl apply -f - >/dev/null <<YAML
apiVersion: syncagent.kcp.io/v1alpha1
kind: PublishedResource
metadata:
  name: publish-$RUN
spec:
  resource:
    apiGroup: $GROUP
    kind: $KIND
    versions: [v1]
  filter:
    resource:
      matchLabels:
        stakater.com/sync: "yes"
  naming:
    namespace: $NS
    name: "{{ .Object.metadata.name }}"
YAML
  eventually "$TIMEOUT" published_schema >/dev/null || {
    kubectl -n "$NS" logs api-syncagent --tail=15 >&2 || true
    fail "no APIResourceSchema for $PLURAL.$GROUP in kcp's APIExport $EXPORT ${TIMEOUT}s after the PublishedResource was created"
  }
  run published_schema
  assert_output --regexp "^v[0-9a-f]+\.$PLURAL\.$GROUP\$"
}

@test "a workspace that binds the APIExport serves the published API" {
  kcp root apply -f - >/dev/null <<YAML
apiVersion: tenancy.kcp.io/v1alpha1
kind: Workspace
metadata:
  name: $WS
spec:
  type:
    name: universal
    path: root
YAML
  ws_ready() { [ "$(kcp root get workspace "$WS" -o jsonpath='{.status.phase}' 2>/dev/null)" = Ready ]; }
  eventually "$TIMEOUT" ws_ready || fail "workspace $WS did not become Ready"
  bind() {
    kcp "root:$WS" apply -f - >/dev/null 2>&1 <<YAML
apiVersion: apis.kcp.io/v1alpha1
kind: APIBinding
metadata:
  name: $EXPORT
spec:
  reference:
    export:
      path: root:provider
      name: $EXPORT
  permissionClaims:
    - group: ""
      resource: events
      all: true
      state: Accepted
YAML
  }
  # kcp's authorizer can lag behind a new workspace (upstream's e2e retries too).
  eventually "$TIMEOUT" bind || fail "could not bind the APIExport in workspace $WS"
  eventually "$TIMEOUT" served || fail "workspace $WS does not serve $PLURAL.$GROUP ${TIMEOUT}s after binding the APIExport"
}

@test "an object created in kcp is synced to the service cluster, with its spec" {
  # The control object first, so that by the time the other is synced the
  # agent has seen both.
  kcp "root:$WS" apply -f - >/dev/null <<YAML
apiVersion: $GROUP/v1
kind: $KIND
metadata:
  name: ignored-$RUN
  namespace: default
spec:
  message: not-for-the-service-$RUN
---
apiVersion: $GROUP/v1
kind: $KIND
metadata:
  name: kept-$RUN
  namespace: default
  labels:
    stakater.com/sync: "yes"
spec:
  message: hello-$RUN
YAML
  eventually "$TIMEOUT" synced_down || {
    kubectl -n "$NS" logs api-syncagent --tail=15 >&2 || true
    fail "kept-$RUN was not copied to namespace $NS of the service cluster within ${TIMEOUT}s"
  }
}

@test "control: an object the PublishedResource's filter leaves out is not synced" {
  run kcp "root:$WS" get "$PLURAL.$GROUP" -n default "ignored-$RUN" -o name
  assert_success
  run local_copy "ignored-$RUN" "{.metadata.name}"
  assert_output ""
}

@test "status written on the service cluster is synced up to the object in kcp" {
  kubectl -n "$NS" patch "$PLURAL.$GROUP" "kept-$RUN" --subresource=status --type=merge \
    -p "{\"status\":{\"phase\":\"Ready-$RUN\"}}" >/dev/null
  eventually "$TIMEOUT" synced_up || fail "the status of kept-$RUN in kcp is not Ready-$RUN ${TIMEOUT}s after it was set on the service cluster"
}

@test "deleting the object in kcp deletes its copy on the service cluster" {
  kcp "root:$WS" delete "$PLURAL.$GROUP" -n default "kept-$RUN" --wait=false >/dev/null
  eventually "$TIMEOUT" gone || fail "kept-$RUN or its copy is still there ${TIMEOUT}s after it was deleted in kcp"
}
