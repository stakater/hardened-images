#!/usr/bin/env bats
# Functional test for pvc-autoresizer (ADR-010). Run by scripts/smoke-test.sh,
# through functional/test.sh and scripts/bats.sh, once the generic smoke pod
# runs the autoresizer in the namespace (image.yaml smoke.args: Prometheus at
# http://prometheus:9090, every 5 seconds, this namespace only).
#
# Proves it does its job, which is to raise the storage request of a claim
# whose volume is nearly full, on a storage class that allows it:
#   - a claim with a limit, on a class annotated resize.topolvm.io/enabled
#     that allows expansion, reported full, has its request raised from 1Gi
#     to 2Gi (+10%, rounded up to a whole Gi), the capacity it saw recorded
#     in resize.topolvm.io/pre_capacity_bytes, and a Resized event;
# Controls, checked after that resize, so the autoresizer has seen them all:
#   - a claim on the same class, reported full, with no limit (the per-claim
#     opt-in) is not changed;
#   - a claim with a limit on the same class, reported 90% free, is not
#     changed;
#   - a claim with a limit, reported full, on an annotated class that does
#     not allow expansion is not changed.
#
# What the kubelet would report comes from a Prometheus of ours
# (PROMETHEUS_IMAGE, tools.env) in the namespace: recording rules give each
# claim fixed kubelet_volume_stats_* values. The volumes are static
# PersistentVolumes of a CSI driver that does not exist: nothing mounts or
# resizes them, the claims only need to be Bound. The storage classes and the
# volumes are cluster-scoped and carry the namespace in their names;
# teardown_file deletes them. The claims have fixed names and are made anew
# by each run, so the test can run again in the namespace (T.2).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export EXPAND=pvc-autoresizer-$NS-expand FIXED=pvc-autoresizer-$NS-fixed
  export CLAIMS="full nolimit roomy fixed"
  delete_objects
  # shellcheck disable=SC2086 # CLAIMS is a list of names
  gone() { [ -z "$(kubectl -n "$NS" get pvc $CLAIMS --ignore-not-found -o name 2>/dev/null)" ]; }
  gone || { echo "the claims of an earlier run are still there: $(kubectl -n "$NS" get pvc 2>&1)" >&2; return 1; }
  make_prometheus
  make_objects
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

pv_name() { echo "pvc-autoresizer-$NS-$1"; }

delete_objects() {
  local c
  # shellcheck disable=SC2086 # CLAIMS is a list of names
  kubectl -n "$NS" delete pvc $CLAIMS --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  for c in $CLAIMS; do
    kubectl delete persistentvolume "$(pv_name "$c")" --ignore-not-found --timeout=60s >/dev/null 2>&1 || true
  done
  kubectl delete storageclass "$EXPAND" "$FIXED" --ignore-not-found >/dev/null 2>&1 || true
}

# One recording rule per claim and statistic: capacity 1Gi and 1000 inodes;
# available bytes as given, 900 inodes free (above the inode threshold).
rules() { # <claim> <available bytes> ...
  local claim free
  echo "groups:"
  echo "  - name: volume-stats"
  echo "    interval: 2s"
  echo "    rules:"
  while [ $# -gt 0 ]; do
    claim=$1 free=$2
    shift 2
    for r in "kubelet_volume_stats_capacity_bytes 1073741824" "kubelet_volume_stats_available_bytes $free" \
      "kubelet_volume_stats_inodes 1000" "kubelet_volume_stats_inodes_free 900"; do
      printf '      - record: %s\n        expr: vector(%s)\n        labels: { namespace: "%s", persistentvolumeclaim: "%s" }\n' \
        "${r% *}" "${r#* }" "$NS" "$claim"
    done
  done
}

make_prometheus() {
  local config
  config=$(printf 'global:\n  evaluation_interval: 2s\nrule_files: [/etc/prometheus/rules.yml]\n')
  kubectl -n "$NS" create configmap prometheus --from-literal=prometheus.yml="$config" \
    --from-literal=rules.yml="$(rules full 0 nolimit 0 roomy 966367641 fixed 0)" \
    --dry-run=client -o yaml | kubectl -n "$NS" apply -f - >/dev/null
  jq -n --arg image "${PROMETHEUS_IMAGE:?PROMETHEUS_IMAGE must be set (tools.env)}" --arg uid "${TEST_RUN_AS_USER:-}" '{
    apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Pod", metadata: { name: "prometheus", labels: { app: "prometheus", "stakater.com/no-internet": "true" } },
      spec: {
        automountServiceAccountToken: false,
        securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
        containers: [ {
          name: "prometheus", image: $image, imagePullPolicy: "IfNotPresent",
          args: [ "--config.file=/etc/prometheus/prometheus.yml", "--storage.tsdb.path=/prometheus" ],
          ports: [ { containerPort: 9090 } ],
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
          readinessProbe: { httpGet: { path: "/-/ready", port: 9090 }, periodSeconds: 3, failureThreshold: 60 },
          volumeMounts: [ { name: "config", mountPath: "/etc/prometheus", readOnly: true }, { name: "data", mountPath: "/prometheus" } ]
        } ],
        volumes: [ { name: "config", configMap: { name: "prometheus" } }, { name: "data", emptyDir: {} } ]
      } },
    { apiVersion: "v1", kind: "Service", metadata: { name: "prometheus" },
      spec: { selector: { app: "prometheus" }, ports: [ { port: 9090, targetPort: 9090 } ] } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null
  kubectl -n "$NS" wait --for=condition=Ready pod/prometheus --timeout=120s >/dev/null || {
    echo "our Prometheus did not become Ready: $(kubectl -n "$NS" logs prometheus --tail=10 2>&1)" >&2
    return 1
  }
}

# A storage class, annotated for the autoresizer, of a provisioner that does
# not exist; a static volume of it per claim, bound to that claim from the
# start; the claim, 1Gi, with a 3Gi limit unless told otherwise.
make_objects() {
  jq -n --arg ns "$NS" --arg expand "$EXPAND" --arg fixed "$FIXED" '
    def sc($name; $allow): { apiVersion: "storage.k8s.io/v1", kind: "StorageClass",
      metadata: { name: $name, annotations: { "resize.topolvm.io/enabled": "true" } },
      provisioner: "kubernetes.io/no-provisioner", allowVolumeExpansion: $allow, volumeBindingMode: "Immediate" };
    def pv($claim; $class): { apiVersion: "v1", kind: "PersistentVolume", metadata: { name: "pvc-autoresizer-\($ns)-\($claim)" },
      spec: { capacity: { storage: "1Gi" }, accessModes: ["ReadWriteOnce"], persistentVolumeReclaimPolicy: "Retain",
        storageClassName: $class, claimRef: { namespace: $ns, name: $claim },
        csi: { driver: "none.functional.stakater.com", volumeHandle: "pvc-autoresizer-\($ns)-\($claim)" } } };
    def pvc($claim; $class; $limit): { apiVersion: "v1", kind: "PersistentVolumeClaim",
      metadata: ({ name: $claim, namespace: $ns } + (if $limit then { annotations: { "resize.topolvm.io/storage_limit": "3Gi" } } else {} end)),
      spec: { accessModes: ["ReadWriteOnce"], storageClassName: $class, volumeName: "pvc-autoresizer-\($ns)-\($claim)",
        resources: { requests: { storage: "1Gi" } } } };
    { apiVersion: "v1", kind: "List", items: [
      sc($expand; true), sc($fixed; false),
      pv("full"; $expand), pv("nolimit"; $expand), pv("roomy"; $expand), pv("fixed"; $fixed),
      pvc("full"; $expand; true), pvc("nolimit"; $expand; false), pvc("roomy"; $expand; true), pvc("fixed"; $fixed; true)
    ] }' | kubectl apply -f - >/dev/null
}

request() { kubectl -n "$NS" get pvc "$1" -o jsonpath='{.spec.resources.requests.storage}'; }
bound() { [ "$(kubectl -n "$NS" get pvc "$1" -o jsonpath='{.status.phase}')" = Bound ]; }
all_bound() {
  local c
  for c in $CLAIMS; do bound "$c" || return 1; done
}
raised() { [ "$(request full)" = 2Gi ]; }

# Only Bound is checked here: the autoresizer may raise the full claim as
# soon as it is Bound, before this case reads its request.
@test "every claim is Bound to its static volume" {
  eventually "$TIMEOUT" all_bound || fail "not every claim became Bound: $(kubectl -n "$NS" get pvc 2>&1)"
}

@test "a full claim with a limit, on a class that allows expansion, has its request raised to 2Gi" {
  eventually "$TIMEOUT" raised ||
    fail "the full claim's request is $(request full), not 2Gi; the autoresizer said: $(kubectl -n "$NS" logs "${TEST_POD:-smoke}" --tail=15 2>&1)"
  run kubectl -n "$NS" get pvc full -o jsonpath='{.metadata.annotations.resize\.topolvm\.io/pre_capacity_bytes}'
  assert_output 1073741824
}

@test "it records a Resized event on the claim it raised" {
  resized_event() {
    kubectl -n "$NS" get events --field-selector involvedObject.kind=PersistentVolumeClaim,involvedObject.name=full,reason=Resized \
      -o jsonpath='{.items[*].message}' | grep -q 'resized to 2Gi'
  }
  eventually 30 resized_event || fail "no Resized event on the full claim: $(kubectl -n "$NS" get events --field-selector involvedObject.name=full 2>&1)"
}

@test "controls: a claim with no limit, a roomy claim, and one on a class that does not allow expansion keep 1Gi" {
  # Three more polls (5 seconds each) after the resize, so each was seen.
  sleep 15
  for c in nolimit roomy fixed; do
    run request "$c"
    assert_output 1Gi
  done
  run kubectl -n "$NS" get pvc nolimit roomy fixed -o jsonpath='{.items[*].metadata.annotations.resize\.topolvm\.io/pre_capacity_bytes}'
  assert_output ""
}
