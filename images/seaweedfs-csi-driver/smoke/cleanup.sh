#!/usr/bin/env bash
# Remove what smoke/deploy.sh and the functional test created outside the test
# namespace (scripts/smoke-test.sh runs this last; the namespace it deletes
# itself): the provisioner's ClusterRole and binding, the StorageClass, and
# any PersistentVolume still bound to a claim of the namespace.
set -uo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
kubectl delete clusterrolebinding "$NS-provisioner" --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl delete clusterrole "$NS-provisioner" --ignore-not-found --wait=false >/dev/null 2>&1 || true
kubectl delete storageclass "$NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
# A volume of this run left behind (a failed case) is deleted. Its
# provisioner's finalizer is released only when the provisioner is gone,
# which is the case once nothing in the namespace runs it.
pvs=$(kubectl get pv -o json 2>/dev/null | jq -r --arg ns "$NS" '.items[] | select(.spec.claimRef.namespace == $ns) | .metadata.name')
for pv in $pvs; do
  kubectl delete pv "$pv" --wait=true --timeout=30s >/dev/null 2>&1 ||
    if ! kubectl -n "$NS" get pod controller >/dev/null 2>&1; then
      kubectl patch pv "$pv" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
    fi
done
